//! Top-level runner: dispatch the parsed [`Cli`] to a subcommand handler,
//! serialize the resulting JSON value to stdout, and map errors to the exit
//! codes the TS surface used (`crate::exit`).
//!
//! Serialization replaces the TS NDJSON envelope (`envelope.ts`): on success we
//! print the handler's `serde_json::Value` directly — pretty by default,
//! compact with `--print-json`. On error we print a one-object error payload
//! `{ "error": <message> }` (compact-or-pretty per the same flag) to stdout and
//! return the mapped exit code, so a JSON consumer always gets parseable output.

use std::io::Read;

use serde_json::{json, Value};

use burin_tui_session_core::{classify_prompt_error, classify_turn_stop, outcome_kind_for_stop};
use burin_tui_util::model_selection_config;
use burin_tui_util::paths::ensure_harn_providers_config;
use burin_tui_util::secret_redaction::{redact_secrets_in_text, redact_secrets_in_value};

use burin_tui_permissions::permission_policy::TrustLevel;

use crate::cli::{Cli, Command};
use crate::command_error::CommandError;
use crate::exit;
use crate::output::print_value;
use crate::subcommands;
use crate::surface_disposition;

/// Resolve the effective project root: the `--project` flag, else CWD.
fn resolve_project_root(cli: &Cli) -> String {
    let raw = cli.project.clone().unwrap_or_else(|| ".".to_string());
    std::fs::canonicalize(&raw)
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or(raw)
}

/// The subcommand's own name, taken from the parsed CLI.
///
/// The variant name *is* the subcommand name, so this needs no table to drift
/// against a catalog of forty-odd commands. Truncating at the first `(` keeps
/// the variant's payload out of the string — that payload can carry a rule id,
/// a path, or a credential, and none of them belong in a name.
fn command_name(command: &Command) -> String {
    let variant = format!("{command:?}");
    let variant = variant.split('(').next().unwrap_or_default().trim();
    let mut name = String::with_capacity(variant.len() + 2);
    for (index, character) in variant.char_indices() {
        if character.is_uppercase() && index > 0 {
            name.push('-');
        }
        name.extend(character.to_lowercase());
    }
    name
}

/// The refusal for a verb this surface does not perform. Panics on a served
/// verb: the runner only routes the `Unserved` inventory rows here, and the
/// disposition test pins that set against the table.
fn unserved_refusal(command: &Command) -> CommandError {
    let name = command_name(command);
    let entry = surface_disposition::unserved(&name)
        .unwrap_or_else(|| panic!("`{name}` was routed as unserved but has no disposition row"));
    surface_disposition::refusal(entry)
}

/// Run the parsed CLI to completion, printing JSON to stdout and returning the
/// process exit code. Reads stdin lazily (only `echo --stdin` consumes it).
pub fn run(cli: Cli) -> i32 {
    // FIRST, before any configuration is resolved: the providers overlay and
    // the dotenv load just below both read the project root unless the
    // workspace is data.
    if cli.workspace_as_data {
        burin_tui_util::workspace_authority::WorkspaceAuthority::declare_data_only();
    } else if cli.ignore_workspace_config {
        burin_tui_util::workspace_authority::WorkspaceAuthority::declare_config_isolated();
    }
    // Name this process on every mutation receipt it goes on to write.
    burin_tui_util::mutation_receipt::declare_invocation("headless", command_name(&cli.command));
    let project_root = resolve_project_root(&cli);
    let print_json = cli.print_json;
    // One resolution of the invocation's workspace-trust posture, handed to
    // every surface that evaluates permission policy (bc#7536). `None` means
    // "resolve from the trust ledger". `--trust-workspace` is an
    // acknowledgement and only ever produces `Some(Trusted)`;
    // `--workspace-as-data` is the one explicit distrust, so no ledger entry or
    // inherited worktree grant can speak for a data-only workspace.
    let explicit_trust = if cli.workspace_as_data {
        Some(TrustLevel::Untrusted)
    } else {
        cli.trust_workspace.then_some(TrustLevel::Trusted)
    };

    if explicit_trust == Some(TrustLevel::Trusted) {
        burin_tui_util::workspace_trust::declare_trusted_for_run(&project_root);
    }
    // After the trust posture, which decides whether the folder's own provider
    // settings count.
    ensure_harn_providers_config(&project_root);
    model_selection_config::apply_persisted_process_environment();

    // `serve`/`attach` own their stdout/stderr and return an exit code directly
    // (`serve` prints a banner / metadata after the child is listening; `attach`
    // runs an async HTTP flow then prints its summary), so they bypass the
    // `Result<Value>` print path below. The Rust headless binary always runs in
    // the JSON-out "headless" shape for `serve` (matching `runServeHeadless`).
    match &cli.command {
        Command::Serve(a) => {
            return subcommands::run_serve(
                &project_root,
                &a.to_passthrough(),
                true,
                print_json,
                explicit_trust,
            )
        }
        Command::Attach(a) => {
            return subcommands::run_attach(&project_root, &a.to_passthrough(), print_json)
        }
        _ => {}
    }

    let result: anyhow::Result<Value> = match &cli.command {
        Command::Help => subcommands::run_help(),
        Command::Version => subcommands::run_version(&project_root),
        Command::ResolveModel(args) => subcommands::run_resolve_model(&project_root, args),
        Command::Echo(args) => {
            let stdin_lines = if args.stdin {
                read_stdin_lines()
            } else {
                Vec::new()
            };
            subcommands::run_echo(args, &stdin_lines)
        }
        Command::Commands => subcommands::run_commands(),
        Command::Checkpoint(args) => subcommands::run_checkpoint(
            &project_root,
            args,
            burin_tui_util::workspace_authority::WorkspaceAuthority::current(),
        ),
        Command::Status(args) => subcommands::run_status(&project_root, args),
        Command::Env(args) => subcommands::run_env(&project_root, args),
        Command::Diagnose => subcommands::run_diagnose(&project_root),
        Command::Preflight(args) => subcommands::run_preflight(&project_root, args),
        Command::Check => subcommands::run_check(&project_root),
        Command::Gui(args) => subcommands::run_gui_handoff(&project_root, &args.to_passthrough()),
        Command::Session(args) => {
            subcommands::run_session_control(&project_root, args, explicit_trust)
        }
        Command::Sessions(args) => subcommands::run_sessions(&project_root, args),
        Command::Agent(args) => {
            subcommands::run_agent(&project_root, cli.project.is_some(), args, explicit_trust)
        }
        Command::Scan => subcommands::run_scan(&project_root),
        // Harn-delegated subcommands — thin `harn`-exec shims (#1379 / #1331).
        Command::Agents(a) => subcommands::run_agents(&project_root, a),
        Command::Context(a) => subcommands::run_context(&project_root, a),
        // Verbs another projection performs. Refused before any dispatch, from
        // the table that also renders their `--help` (bc#7579, bc#7578).
        Command::Setup(_) => subcommands::run_setup(&project_root),
        Command::Eval(_) | Command::Teardown(_) => Err(unserved_refusal(&cli.command).into()),
        // Local credential-store port.
        Command::Keys(a) => subcommands::run_keys(&project_root, &a.to_passthrough()),
        Command::Import(a) => subcommands::run_import(&project_root, &a.to_passthrough()),
        Command::ImportPack(a) => subcommands::run_import_pack(&project_root, &a.to_passthrough()),
        Command::Learn(a) => subcommands::run_learn(&project_root, &a.to_passthrough()),
        Command::Memory(a) => subcommands::run_memory(&project_root, &a.to_passthrough()),
        Command::Librarian(a) => subcommands::run_librarian(&project_root, &a.to_passthrough()),
        Command::MergeCaptain(a) => subcommands::run_merge_captain(&project_root, a),
        Command::PathMetadata(a) => subcommands::run_path_metadata(&project_root, a),
        Command::Persona(a) => subcommands::run_persona(&project_root, a),
        Command::PlanReview(a) => subcommands::run_plan_review(&project_root, a),
        Command::PrMonitor(a) => subcommands::run_pr_monitor(&project_root, &a.to_passthrough()),
        Command::Triage(a) => subcommands::run_triage(&project_root, a),
        Command::RepoHud(a) => subcommands::run_repo_hud(&project_root, &a.to_passthrough()),
        Command::Repl => subcommands::run_repl(&project_root),
        Command::Sandbox(a) => subcommands::run_sandbox(&project_root, a, explicit_trust),
        Command::Subagents(a) => subcommands::run_subagents(&project_root, &a.to_action_args()),
        // Local-subsystem ports (#1379): Burin persists approval/permission
        // documents and Harn evaluates them; channels reads the transcript
        // (+ a harn-delegated `emit`); workflow drives `harn orchestrator`.
        Command::Approvals(a) => subcommands::run_approvals(&project_root, &a.to_action_args()),
        Command::Permissions(a) => {
            subcommands::run_permissions(&project_root, &a.to_action_args(), explicit_trust)
        }
        Command::Channels(a) => subcommands::run_channels(&project_root, &a.to_passthrough()),
        Command::Workflow(a) => subcommands::run_workflow(&project_root, a),
        // `serve`/`attach` are handled above (they return an exit code directly).
        Command::Serve(_) | Command::Attach(_) => unreachable!("handled above"),
    };

    match result {
        Ok(value) => {
            print_value(&value, print_json);
            exit::OK
        }
        Err(error) => {
            if let Some(command_error) = error.downcast_ref::<CommandError>() {
                print_value(&command_error.value, print_json);
                return command_error.exit_code;
            }
            if let Some(preparation_error) =
                error.downcast_ref::<burin_tui_engine::PreparedRunError>()
            {
                print_value(&prepared_run_error_value(preparation_error), print_json);
                return exit::ERROR;
            }
            let message = format!("{error:#}");
            let code = exit_code_for(&message);
            // Even failures before a terminal event need a structured incomplete
            // result and a measured class; typed causes precede prose fallback.
            let prompt_error = error.downcast_ref::<crate::engine_driver::PromptResponseError>();
            let message = strip_sentinel(&message);
            let value = match (
                prompt_error,
                error.downcast_ref::<burin_tui_engine::ProviderConfigurationError>(),
                error.downcast_ref::<burin_tui_util::model_catalog::ResolveError>(),
            ) {
                (Some(error), _, _) => bare_error_value_with_data(&message, error.data.as_ref()),
                (None, Some(configuration_error), _) => {
                    let mut value = bare_error_value_classified(&message, |_| {
                        burin_tui_session_core::TurnStopClass::ProviderMisconfigured
                    });
                    value["configuration_error"] = json!(configuration_error);
                    value
                }
                (None, None, Some(model_error)) => {
                    use burin_tui_util::model_catalog::ResolveError;
                    let mut value = match model_error {
                        ResolveError::NoAutomaticModelReady | ResolveError::MissingDefaultModel => {
                            bare_error_value_classified(&message, |_| {
                                burin_tui_session_core::TurnStopClass::ProviderMisconfigured
                            })
                        }
                        _ => bare_error_value(&message),
                    };
                    value["reason"] = json!(model_error.code());
                    value
                }
                (None, None, None) => bare_error_value(&message),
            };
            print_value(&value, print_json);
            code
        }
    }
}

fn prepared_run_error_value(error: &burin_tui_engine::PreparedRunError) -> Value {
    use burin_tui_engine::PreparationOutcome;
    use burin_tui_session_core::TurnStopClass;

    let (class, preparation) = match &error.0 {
        PreparationOutcome::NeedsApproval {
            batched_requests,
            receipt,
        } => (
            TurnStopClass::ToolPolicyRejected,
            json!({"kind": "needs_approval", "batch": batched_requests, "receipt": receipt}),
        ),
        PreparationOutcome::Blocked {
            diagnostics,
            receipt,
        } => (
            if diagnostics.iter().any(|diagnostic| {
                matches!(
                    diagnostic.code.as_str(),
                    "policy_denied" | "approval_unavailable" | "budget_ceiling"
                )
            }) {
                TurnStopClass::ToolPolicyRejected
            } else {
                TurnStopClass::GenericThrow
            },
            json!({"kind": "blocked", "diagnostics": diagnostics, "receipt": receipt}),
        ),
        PreparationOutcome::Ready { .. } => (
            TurnStopClass::GenericThrow,
            json!({"kind": "unexpected_ready"}),
        ),
    };
    let mut value = bare_error_value_classified(&error.to_string(), |_| class);
    value["preparation"] = redact_secrets_in_value(&preparation);
    value
}

/// Map an error message to an exit code via its sentinel prefix. Handlers tag
/// usage errors with `[usage]` (exit 2) and the agent no-response case with
/// `[no-response]` (exit 70); everything else is a generic error (exit 1).
pub(crate) fn exit_code_for(message: &str) -> i32 {
    if message.contains("[usage]") {
        exit::USAGE
    } else if message.contains("[no-response]") {
        exit::NO_RESPONSE
    } else {
        exit::ERROR
    }
}

/// Strip the leading sentinel tag from an error message for clean output.
fn strip_sentinel(message: &str) -> String {
    message
        .replacen("[usage] ", "", 1)
        .replacen("[no-response] ", "", 1)
}

/// Read the production projection rather than maintaining a test-only classifier.
#[cfg(test)]
fn classify_bare_error_outcome_kind(message: &str) -> String {
    bare_error_value(message)["outcome_kind"]
        .as_str()
        .expect("outcome_kind must never serialize as null")
        .to_string()
}

/// Keep a bare failure recognizable to the eval reader, with a non-null outcome.
fn bare_error_value(message: &str) -> Value {
    bare_error_value_classified(message, classify_turn_stop)
}

fn bare_error_value_with_data(message: &str, data: Option<&Value>) -> Value {
    bare_error_value_classified(message, |message| classify_prompt_error(message, data))
}

fn bare_error_value_classified(
    message: &str,
    classify: impl FnOnce(&str) -> burin_tui_session_core::TurnStopClass,
) -> Value {
    let message = redact_secrets_in_text(message);
    let terminal_class = classify(&message);
    json!({
        "error": message,
        "completed": false,
        "outcome_kind": outcome_kind_for_stop(terminal_class),
        "terminal_class": terminal_class.as_str(),
    })
}

/// Slurp stdin into newline-split lines (for `echo --stdin`).
fn read_stdin_lines() -> Vec<String> {
    let mut raw = String::new();
    if std::io::stdin().read_to_string(&mut raw).is_err() {
        return Vec::new();
    }
    raw.lines().map(str::to_string).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    use burin_tui_util::test_env::EnvGuard;
    use clap::Parser as _;

    #[test]
    fn preparation_diagnostics_outweigh_incidental_credential_words() {
        for (code, class) in [
            ("policy_denied", "tool_policy_rejected"),
            ("approval_unavailable", "tool_policy_rejected"),
            ("budget_ceiling", "tool_policy_rejected"),
            ("future_diagnostic", "generic_throw"),
        ] {
            let mut diagnostics = json!([{
                "code": code,
                "message": "provider credential OPENAI_API_KEY=sk-test-secret-1234567890 was not admitted",
                "requirement_fingerprint": "fixture-requirement",
                "actionable": "Review the structured requirement.",
            }]);
            let error =
                burin_tui_engine::PreparedRunError(burin_tui_engine::PreparationOutcome::Blocked {
                    diagnostics: serde_json::from_value(diagnostics.clone()).unwrap(),
                    receipt: None,
                });
            let value = prepared_run_error_value(&error);
            assert_eq!(value["completed"], false);
            assert_eq!(value["terminal_class"], class, "{code}");
            diagnostics[0]["message"] =
                json!("provider credential OPENAI_API_KEY=[redacted] was not admitted");
            assert_eq!(value["preparation"]["diagnostics"], diagnostics);
            assert_eq!(value["preparation"]["receipt"], Value::Null);
            assert!(!value.to_string().contains("sk-test-secret-1234567890"));
        }
    }

    /// bc#7579 / bc#7578: each unserved verb, parsed as a user would type it,
    /// resolves to a typed refusal naming itself; a served verb never does.
    #[test]
    fn unserved_verbs_refuse_from_the_parsed_command() {
        for argv in [
            &["burin", "eval", "fixture"][..],
            &["burin", "teardown", "--json"],
        ] {
            let cli = Cli::try_parse_from(argv).unwrap();
            let error = unserved_refusal(&cli.command);
            assert_eq!(error.exit_code, exit::USAGE, "{argv:?}");
            assert_eq!(error.value["kind"], surface_disposition::REFUSAL_KIND);
            assert_eq!(error.value["subcommand"], argv[1]);
            assert!(!error.value["ok"].as_bool().unwrap());
        }
        let served = Cli::try_parse_from(["burin", "status"]).unwrap();
        assert!(surface_disposition::unserved(&command_name(&served.command)).is_none());
    }

    #[test]
    fn run_applies_persisted_shared_config_before_dispatch() {
        let _guard = EnvGuard::new(&[
            "BURIN_HOME",
            "HARN_HOST_PROVIDERS_CONFIG",
            "HARN_PROVIDERS_CONFIG",
            "HARN_LLM_PROVIDER",
            "HARN_LLM_MODEL",
            "BURIN_HARN_STEP_JUDGE_JSON",
        ]);
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("config.json"),
            serde_json::json!({
                "tui": {
                    "session": {
                        "conversationLanguage": "ja",
                        // A key a retired setting left behind: it must be
                        // ignored, and must not reach the engine's environment.
                        "stepJudge": {
                            "enabled": true,
                            "rubric": "adversarial"
                        }
                    }
                },
                "modelSelection": {
                    "provider": "fixture",
                    "modelId": "fixture-deep",
                    "preference": "user",
                    "reasoningEffort": "high"
                }
            })
            .to_string(),
        )
        .unwrap();
        std::env::set_var("BURIN_HOME", dir.path());

        let code = run(Cli {
            project: Some(dir.path().to_string_lossy().into_owned()),
            print_json: true,
            trust_workspace: false,
            workspace_as_data: false,
            ignore_workspace_config: false,
            command: Command::Version,
        });

        assert_eq!(code, exit::OK);
        assert_eq!(std::env::var("HARN_LLM_PROVIDER").as_deref(), Ok("fixture"));
        assert_eq!(
            std::env::var("HARN_LLM_MODEL").as_deref(),
            Ok("fixture-deep")
        );
        assert!(std::env::var("BURIN_HARN_STEP_JUDGE_JSON").is_err());
    }

    #[test]
    fn trust_for_a_run_comes_before_the_folders_provider_settings() {
        let _guard = EnvGuard::new(&[
            "BURIN_HOME",
            "HARN_HOST_PROVIDERS_CONFIG",
            "BURIN_PROVIDERS_CONFIG",
            "HARN_LLM_PROVIDER",
            "HARN_LLM_MODEL",
        ]);
        let home = tempfile::tempdir().unwrap();
        std::env::set_var("BURIN_HOME", home.path());
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let providers = root.join("Sources/BurinCore/Resources/providers.toml");
        std::fs::create_dir_all(providers.parent().unwrap()).unwrap();
        std::fs::write(&providers, "[providers]\n").unwrap();
        for trust_workspace in [false, true] {
            std::env::remove_var("HARN_HOST_PROVIDERS_CONFIG");
            run(Cli {
                project: Some(root.to_string_lossy().into_owned()),
                print_json: true,
                trust_workspace,
                workspace_as_data: false,
                ignore_workspace_config: false,
                command: Command::Version,
            });
            let used = std::env::var_os("HARN_HOST_PROVIDERS_CONFIG");
            assert_eq!(
                used.is_some_and(|path| path == providers.as_os_str()),
                trust_workspace
            );
        }
    }

    #[test]
    fn usage_message_maps_to_exit_2() {
        assert_eq!(exit_code_for("[usage] bad action"), exit::USAGE);
    }

    #[test]
    fn no_response_message_maps_to_exit_70() {
        assert_eq!(
            exit_code_for("[no-response] agent produced nothing"),
            exit::NO_RESPONSE
        );
    }

    #[test]
    fn generic_message_maps_to_exit_1() {
        assert_eq!(exit_code_for("harn binary not found"), exit::ERROR);
    }

    #[test]
    fn strip_sentinel_removes_only_the_tag() {
        assert_eq!(strip_sentinel("[usage] do better"), "do better");
        assert_eq!(strip_sentinel("[no-response] nothing"), "nothing");
        assert_eq!(strip_sentinel("plain error"), "plain error");
    }

    #[test]
    fn missing_tool_name_dispatch_failure_is_tagged_not_null() {
        // The exact bare error observed in the meter evidence
        // (eval-go-engine-20260608-235300-t5): the agent loop threw on a
        // tool-call with no `tool_name` and the headless surface emitted a bare
        // `{ "error": ... }` with no `outcome_kind`. After the fix it must carry
        // a NAMED kind so the meter can distinguish a harness dispatch-failure
        // stop from a model give-up.
        let message =
            "session/prompt error [-32000]: error: Thrown: agent_loop: tool_caller result \
             missing `tool_name`";
        assert_eq!(
            classify_bare_error_outcome_kind(message),
            "tool_dispatch_failed"
        );
        let value = bare_error_value_with_data(message, None);
        assert_eq!(value["completed"], json!(false));
        assert_eq!(value["outcome_kind"], json!("tool_dispatch_failed"));
        assert!(
            value["outcome_kind"].is_string(),
            "outcome_kind must never serialize as null"
        );
    }

    #[test]
    fn typed_prompt_error_drives_headless_meter_fields() {
        let data = json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "tool_policy_rejected",
        });
        let value = bare_error_value_with_data(
            "provider rate limit 429 in /tmp/run-429/result",
            Some(&data),
        );
        assert_eq!(value["terminal_class"], json!("tool_policy_rejected"));
        assert_eq!(value["outcome_kind"], json!("loop_exit_untagged"));
    }

    #[test]
    fn typed_resource_busy_error_drives_headless_meter_fields() {
        let data = json!({
            "schema": "harn.acp.prompt_error.v1",
            "terminalClass": "resource_busy",
        });
        let value = bare_error_value_with_data("session_store: database is locked", Some(&data));
        assert_eq!(value["terminal_class"], json!("resource_busy"));
        assert_eq!(value["outcome_kind"], json!("runtime_resource_busy"));
    }

    #[test]
    fn bare_error_value_redacts_secret_values() {
        let api_key = "sk-test-secret-1234567890";
        let bearer = "provider-secret-key";
        let message = format!(
            "session/prompt error [-32000]: OPENAI_API_KEY={api_key}\n\
             Authorization: Bearer {bearer}"
        );

        let value = bare_error_value_with_data(&message, None);
        let error = value["error"].as_str().expect("error text");
        assert!(error.contains("OPENAI_API_KEY=[redacted]"), "{error}");
        assert!(
            error.contains("Authorization: Bearer [redacted]"),
            "{error}"
        );
        assert!(!error.contains(api_key), "{error}");
        assert!(!error.contains(bearer), "{error}");
        assert_eq!(value["outcome_kind"], json!("tool_dispatch_failed"));
    }

    #[test]
    fn empty_tool_name_filter_dispatch_failure_is_tagged() {
        // Pairs with the sibling empty-name-filter fix: whatever wording the
        // filter surfaces for an empty tool name, the bare-error seam still maps
        // it to the same harness dispatch-failure kind.
        for message in [
            "agent_loop: empty tool name in tool_caller result",
            "tool dispatch failed: tool name is empty",
            "empty_tool_name_detected by tool surface filter",
        ] {
            assert_eq!(
                classify_bare_error_outcome_kind(message),
                "tool_dispatch_failed",
                "message {message:?} should be tool_dispatch_failed"
            );
        }
    }

    #[test]
    fn unrecognized_bare_error_falls_back_to_loop_exit_untagged() {
        // The catch-all guarantees NO bare-error exit path serializes null.
        let message = "harn binary not found on PATH";
        assert_eq!(
            classify_bare_error_outcome_kind(message),
            "loop_exit_untagged"
        );
        let value = bare_error_value(message);
        assert_eq!(value["outcome_kind"], json!("loop_exit_untagged"));
        assert!(value["outcome_kind"].is_string());
    }

    /// REGRESSION GUARD (#6255): a missing provider credential is a diagnosed
    /// configuration error, not an arbitrary runtime throw. `bare_error_value`
    /// pinned every bare failure to `generic_throw` while the shared taxonomy
    /// already called this one `provider_misconfigured`.
    #[test]
    fn missing_provider_credential_is_classified_not_pinned_to_generic_throw() {
        let message = "provider 'anthropic' requires an API key but none is set. Set \
                       ANTHROPIC_API_KEY in the environment, or put it in a '.env' file.";

        let value = bare_error_value(message);

        assert_eq!(value["terminal_class"], json!("provider_misconfigured"));
        assert_eq!(value["completed"], json!(false));
        assert!(
            value["outcome_kind"].is_string(),
            "outcome_kind must never serialize as null"
        );
    }

    /// Golden net (burin#3757 PR2): after routing through the SHARED
    /// `classify_turn_stop`, every representative legacy string returns EXACTLY
    /// the `outcome_kind` the pre-unification classifier returned. The typed
    /// resource-busy path is covered separately and does not alter prose fallback.
    #[test]
    fn golden_outcome_kind_is_byte_identical_for_single_signature_strings() {
        let cases: &[(&str, &str)] = &[
            // dispatch signatures -> tool_dispatch_failed (unchanged)
            (
                "session/prompt error [-32000]: Thrown: agent_loop: tool_caller result missing `tool_name`",
                "tool_dispatch_failed",
            ),
            (
                "agent_loop: empty tool name in tool_caller result",
                "tool_dispatch_failed",
            ),
            (
                "tool dispatch failed: tool name is empty",
                "tool_dispatch_failed",
            ),
            // everything else -> loop_exit_untagged (unchanged)
            (
                "Thrown: Error [tool_rejected]: bridged builtin blocked",
                "loop_exit_untagged",
            ),
            (
                "No LLM provider configured: missing API key",
                "loop_exit_untagged",
            ),
            (
                "provider error: 429 Too Many Requests: rate limit exceeded",
                "loop_exit_untagged",
            ),
            ("the model request timed out after 120s", "loop_exit_untagged"),
            ("harn binary not found on PATH", "loop_exit_untagged"),
        ];
        for (message, want) in cases {
            assert_eq!(
                classify_bare_error_outcome_kind(message),
                *want,
                "message: {message:?}"
            );
        }
    }

    /// Reconciled latent bug (burin#3757 PR2). BEFORE unification the headless
    /// classifier matched the generic `agent_loop:` / `session/prompt error`
    /// dispatch wrapper FIRST, so a provider misconfiguration surfaced through
    /// the agent loop was mislabeled `tool_dispatch_failed`. The unified
    /// root-cause-first order recognizes the concrete provider cause, so this
    /// collision string now tags `loop_exit_untagged` (not a real tool-dispatch
    /// failure). This is the ONE documented output change; it is diagnostic
    /// bucketing only and does not affect pass/fail grading.
    #[test]
    fn collision_provider_misconfig_through_agent_loop_no_longer_tool_dispatch_failed() {
        let message = "session/prompt error [-32000]: Thrown: agent_loop: No LLM provider \
                       configured: missing API key";
        // Old behaviour: "tool_dispatch_failed". New reconciled behaviour:
        assert_eq!(
            classify_bare_error_outcome_kind(message),
            "loop_exit_untagged"
        );
    }

    /// A host-bridge `-32601` "not implemented" throw is a harness dispatch
    /// failure (an internal helper reached for a tool the host does not
    /// implement), not a model give-up, so it buckets with the other dispatch
    /// signatures as `tool_dispatch_failed` rather than the generic
    /// `loop_exit_untagged`.
    #[test]
    fn host_bridge_unimplemented_is_tool_dispatch_failed() {
        let message = "error: Thrown: Runtime error: Host error (-32601): host bridge tool \
                       'evaluate_burin_user_reminder_rules' is not implemented by \
                       BurinHostResponder --> /Users/me/project/agent-loop.harn:2536:46";
        assert_eq!(
            classify_bare_error_outcome_kind(message),
            "tool_dispatch_failed"
        );
    }
}

#[cfg(test)]
mod invocation_name_tests {
    use super::command_name;
    use crate::cli::Cli;
    use clap::Parser;

    fn name_of(argv: &[&str]) -> String {
        let mut full = vec!["burin"];
        full.extend_from_slice(argv);
        command_name(&Cli::parse_from(full).command)
    }

    /// A global flag ahead of the subcommand is exactly the case an argv scan
    /// gets wrong, and the case the #6472 probe ran.
    #[test]
    fn the_command_name_survives_a_leading_global_flag() {
        assert_eq!(
            name_of(&[
                "--project",
                "/tmp/proj",
                "approvals",
                "revoke",
                "allow-a728d03b"
            ]),
            "approvals"
        );
        assert_eq!(name_of(&["approvals", "list"]), "approvals");
        assert_eq!(
            name_of(&[
                "--print-json",
                "permissions",
                "add",
                "allow",
                "--tool",
                "edit"
            ]),
            "permissions"
        );
    }

    /// The name is a name: no argument payload rides along, whatever the
    /// subcommand's arguments happened to contain.
    #[test]
    fn the_command_name_carries_no_argument_values() {
        let name = name_of(&["approvals", "revoke", "allow-a728d03b"]);
        assert!(!name.contains("allow-a728d03b"), "{name}");
        assert!(!name.contains('('), "{name}");
        assert!(
            name.chars().all(|c| c.is_ascii_lowercase() || c == '-'),
            "{name}"
        );
    }
}
