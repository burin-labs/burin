//! Engine-driven subcommands: `agent` and `scan`. These drive the in-process
//! harn ACP engine via [`crate::engine_driver`] — no `harn serve acp`
//! subprocess (the de-risk proven in `engine/examples/spike.rs`, #1366).
//!
//! This file owns the two subcommand entry points and the step that turns CLI
//! arguments into a validated runtime configuration. The substantive policy
//! lives in one module each:
//!
//! - [`pipeline_input`] — what this run injects into the Harn pipeline input;
//! - [`outcome`] — whether the settled turn succeeded, and how to say so;
//! - [`observability`] — what the turn leaves behind (usage, artifacts, and the
//!   structured envelope a failure carries).

use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::Result;
use burin_tui_engine::{llm_mock::Mode as LlmMockMode, BudgetConfig};
use burin_tui_host::{PeerCoordinationVerdict as Verdict, PermissionPolicy};
use burin_tui_permissions::permission_policy::{
    approval_rung, approval_rung_names, workspace_trust_denies_mutations, ApprovalMode,
    ApprovalResolver, ApprovalRung, TrustLevel,
};
use burin_tui_util::{
    git_checkpoint::{checkpoint_value, create_checkpoint, GitCheckpoint},
    github_pr_context::{build_agent_task, GitHubPrContextOptions},
    local_diff_context::{build_agent_task as build_local_diff_task, LocalDiffContextOptions},
    review_repo_context,
    session_config::merge_pipeline_input_overlays,
    workspace_authority::WorkspaceAuthority,
    workspace_mode::{WorkspaceMode, WorkspaceSelection},
};
use serde_json::{json, Map, Value};

use super::model_resolution::privacy_admission_refusal;
use super::selfcontained::usage_err;
use crate::cli::AgentArgs;
use crate::engine_driver::{
    agent_turn_to_value, run_agent_turn, AgentTurn, AgentTurnRuntime, ControlSocketSpec,
};
use crate::local_server;
use crate::model_resolve::{resolve_model, resolve_model_route, ResolvedModel};

mod observability;
mod outcome;
mod pipeline_input;
mod reasoning_effort;
mod review_context;
#[cfg(test)]
mod testing;

use observability::{
    attach_observability_artifacts, attach_observability_error, settle_prompt_turn,
};
use outcome::{
    agent_turn_command_error, agent_turn_command_succeeds, agent_turn_outcome_with_requirements,
    attach_agent_turn_outcome, incomplete_message, AgentTurnOutcomeRequirements,
};
use pipeline_input::{
    agent_pipeline_input_overlay, load_review_prior_findings, validate_review_input_args,
};
use reasoning_effort::ReasoningEffortRequest;

/// Default wall-clock budget for an `agent` turn when `--timeout` is not given.
/// This is the total session cap, not an inactivity bound. It is a runaway
/// backstop sized above ordinary edit-and-test work; stalls are the inactivity
/// bound's job and cost is the spending limit's.
const DEFAULT_TURN_TIMEOUT_SECS: u64 = 1_800;

/// `scan` has no flags and no model-visible edits; it keeps the short wall
/// and inactivity bound it always had, not the agent-turn default.
const SCAN_TIMEOUT_SECS: u64 = 180;

// A default wall at or below the inactivity bound clamps the inactivity bound
// to the wall, so a frameless stall burns the whole budget instead of failing fast.
const _: () = assert!(DEFAULT_TURN_TIMEOUT_SECS > DEFAULT_INACTIVITY_TIMEOUT_SECS);

/// Default inactivity bound: the longest stretch with no progress the driver
/// tolerates before declaring a stall, independent of the wall-clock budget.
///
/// Sized from the harn sender side: harn streams `call_progress` deltas during
/// LLM calls (re-arming liveness), but emits NO frames during a single tool /
/// command execution — only `tool_call`(pending) at start and
/// `tool_call_update` at completion. So the longest legitimate frameless gap is
/// one tool run, and harn's own host-bridge caps any single tool call at 300s
/// (`harn-vm/src/bridge.rs::DEFAULT_TIMEOUT`). Any frameless gap longer than
/// 300s therefore means harn itself would already have failed the tool: it is a
/// genuine wedge (e.g. the post-classification routing stall that emits zero
/// frames for 5-8 min), not healthy long work. 300s catches that while never
/// killing a tool that runs to harn's own ceiling.
const DEFAULT_INACTIVITY_TIMEOUT_SECS: u64 = 300;

/// Largest seconds value that can cross Harn's signed-integer wire boundary
/// after conversion to milliseconds.
const MAX_HARN_TIMEOUT_SECS: u64 = (i64::MAX as u64) / 1_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum AgentDeadlineSource {
    Explicit,
    Default,
}

impl AgentDeadlineSource {
    const fn receipt_value(self) -> &'static str {
        match self {
            Self::Explicit => "headless_explicit_timeout",
            Self::Default => "headless_default_timeout",
        }
    }
}

/// One resolved timeout contract drives both the Rust watchdog and Harn's
/// cooperative loop deadline. Keeping the source beside the resolved durations
/// prevents the pipeline projection from reinterpreting optional CLI input.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct AgentTurnTimeouts {
    inactivity: Duration,
    wall_clock: Duration,
    wall_clock_ms: i64,
    deadline_source: AgentDeadlineSource,
}

fn llm_mock_mode_from_args(args: &AgentArgs) -> LlmMockMode {
    if let Some(path) = args.llm_mock.as_ref() {
        return LlmMockMode::replay(PathBuf::from(path));
    }
    if let Some(path) = args.llm_mock_record.as_ref() {
        return LlmMockMode::Record(PathBuf::from(path));
    }
    LlmMockMode::from_environment()
}

/// Admit `--receipt` before the session starts, or refuse it, and return the
/// one absolute path every later reader uses.
///
/// The receipt is review mode's whole deliverable and its path is known before
/// the first model call, so a path the run cannot write is refused here, in
/// the preflight. Left to the pipeline, a destination outside the run's write
/// scope was discovered only after the full budget was spent (bc#9594). The
/// question goes to the run's own engine configuration and Harn's own scope
/// check, never to a copy of the rule.
///
/// A relative path is resolved against the canonical project root, because
/// that is the working directory `session/new` gives Harn and so the base the
/// receipt writer resolves against. Resolving it against the launcher's
/// directory instead let the preflight, the writer and the final check name
/// three different files whenever `--project` was not the launch directory.
///
/// The host named the path, so the host also makes its directory. Leaving
/// that to the pipeline turned a missing parent directory into a tool error
/// the model could only respond to by retrying. The scope check comes first so
/// a refused path never leaves a directory behind.
fn admit_review_receipt_path(
    args: &AgentArgs,
    budget: BudgetConfig,
    project_root: &str,
    receipt: &str,
) -> Result<String> {
    let refuse = |reason: &str| {
        usage_err(&format!(
            "--receipt {receipt} cannot be written by this review: {reason}. \
             Permit the receipt path (point --receipt inside the project, or rerun with \
             --sandbox-profile unrestricted) and rerun the review."
        ))
    };
    let project_root = Path::new(project_root);
    let project_root = project_root
        .canonicalize()
        .unwrap_or_else(|_| project_root.to_path_buf());
    let path = project_root.join(receipt.trim());
    let engine = crate::engine_driver::agent_turn_engine_config(
        budget,
        args.sandbox_profile.as_deref(),
        args.mode.trim(),
        &project_root,
        &args.read_roots,
    )?;
    burin_tui_engine::refuse_unwritable_run_path(&engine, &project_root, &path)
        .map_err(|reason| refuse(&reason))?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|error| refuse(&format!("its directory could not be created: {error}")))?;
    }
    Ok(path.to_string_lossy().into_owned())
}

fn resolve_agent_model(
    project_root: &str,
    requested_model: Option<&str>,
    llm_mock_mode: &LlmMockMode,
) -> Result<ResolvedModel> {
    // A pure replay never reaches the provider, so it resolves the model
    // without the missing-key preflight. A replay that goes live after its
    // prefix is preflighted exactly like a live run.
    if !llm_mock_mode.provider_io() {
        return match resolve_model(project_root, requested_model) {
            Ok(model) => Ok(model),
            Err(crate::model_resolve::ResolveError::NoAutomaticModelReady) => {
                let catalog = burin_tui_util::model_catalog::ProviderCatalog::try_load_for_project(
                    project_root,
                )
                .map_err(|error| {
                    anyhow::anyhow!("could not load the provider catalog: {error:?}")
                })?;
                catalog
                    .recommended_local_model()
                    .ok_or_else(|| crate::model_resolve::ResolveError::NoAutomaticModelReady.into())
            }
            Err(error) => Err(error.into()),
        };
    }
    match resolve_model_route(project_root, requested_model) {
        Ok(model) => Ok(model),
        Err(error @ crate::model_resolve::ResolveError::MissingApiKey { .. })
            if requested_model.is_none()
                && burin_tui_util::model_catalog::ambient_model_pin().is_none() =>
        {
            let suggestion = resolve_model(project_root, None).ok().and_then(|model| {
                crate::model_resolve::unavailable_route_suggestion(
                    project_root,
                    &model,
                    true,
                    burin_tui_util::model_catalog::RouteProbe::Unknown,
                )
            });
            match suggestion {
                Some(route) => {
                    let message =
                        crate::model_resolve::message_with_suggestion(&error.to_string(), &route);
                    Err(anyhow::anyhow!(message))
                }
                None => Err(error.into()),
            }
        }
        Err(error) => Err(error.into()),
    }
}

/// The rung `--approve` named, defaulting to `auto` when the flag is absent.
///
/// One lookup for all three of the flag's meanings, so they cannot drift apart:
/// the rule-set overlay Harn evaluates, the resolver that answers an `ask`, and
/// whether the operator authorized the run envelope. The table lives in
/// `burin-tui-permissions` and is the only place a spelling is decided.
///
/// An unrecognized value is refused by [`validate_agent_args`] before this runs,
/// so the `expect` here is reachable only if that validation is removed.
fn approval_rung_for(approve: Option<&str>) -> ApprovalRung {
    let requested = approve.map(str::trim).filter(|value| !value.is_empty());
    approval_rung(requested.unwrap_or("auto")).expect("--approve validated before use")
}

/// The mode overlay the projected `approval_policy` carries (bc#6486), so Harn
/// evaluates the user's rules under the rung the flag named.
///
/// Distinct from [`permission_policy_for`], which only decides how an
/// already-raised `session/request_permission` is answered.
fn approval_mode_for(approve: Option<&str>) -> ApprovalMode {
    approval_rung_for(approve).mode
}

/// Who answers a call the rule set sent to `ask`.
///
/// The third axis, and the one that makes `auto-review` mean anything: the rung
/// keeps the `auto-edit` rule set, so commands and network still reach `ask`,
/// and this value is what decides that a reviewer answers them instead of the
/// run dying at `approval_unavailable`.
fn approval_resolver_for(approve: Option<&str>) -> ApprovalResolver {
    approval_rung_for(approve).resolver
}

/// How headless answers a `session/request_permission`: it cannot.
///
/// Once the merged policy reaches Harn (bc#6486), a request arriving here means
/// the user's rules said `ask` — Harn settles `allow` and `deny` inside the VM
/// and only asks when it cannot decide. There is no human on this surface and
/// no bridge to one, so the only honest answer is that the approval cannot be
/// obtained. Answering yes, which `--approve auto` used to do, silently granted
/// exactly the calls a rule had singled out for review (bc#6524).
///
/// The mode does not appear here on purpose. It selects the overlay Harn
/// evaluates, not how an already-raised request is answered, and every mode
/// reaches the same wall.
///
/// This wall is for the user's `ask` rules only. A Harn command-policy risk
/// label also routes to consent, and nobody singled THAT command out for review
/// -- a deterministic scanner classified it. Answering it here refused work an
/// authorized run was allowed to do, so it is settled by
/// [`crate::engine_driver::command_consent_for`] against run authority instead.
///
/// The one exception is a run with a control socket. Its controller is the
/// process that launched it and can answer, so the ask is forwarded there
/// ([`crate::control_asks`]). The forwarder refuses on timeout, on a stop, and
/// on any answer other than an explicit allow, so no path without an answer
/// grants.
fn permission_policy_for(
    _approve: Option<&str>,
    forward_to: Option<&ControlSocketSpec>,
) -> PermissionPolicy {
    if let Some(spec) = forward_to {
        return PermissionPolicy::Forward(spec.asks.clone());
    }
    PermissionPolicy::DenyAll(
        "approval_unavailable: a permission rule asked for approval and this host cannot obtain \
         one. Change the rule to `allow`, or run the task interactively."
            .to_string(),
    )
}

/// Whether the operator authorized the run envelope up front.
///
/// Deliberately not derived from [`permission_policy_for`]. Run authority asks
/// once, before any tool runs, whether this prepared run may proceed at all;
/// the permission policy answers a per-tool `ask` raised by the user's own
/// rules. While the two were one value, a fail-closed tool answer refused the
/// entire run before a single tool call — which is why `--approve prompt` runs
/// died at `approval_unavailable` without the permission layer ever being
/// consulted. `--approve auto` remains the operator saying yes to the envelope.
fn approval_available_for(approve: Option<&str>) -> bool {
    approval_rung_for(approve).authorizes_run_envelope
}

/// `agent` — run one task to completion against the in-process engine and
/// return the assistant text + tool/host trace. Returns a `[no-response]`
/// error (mapped to exit 70 by the runner) when the turn completes with no
/// final assistant text.
///
/// `explicit_trust` is the invocation's workspace-trust posture, resolved once
/// by the runner from the global `--trust-workspace` and handed to every
/// permission-evaluating surface (bc#7536), so `permissions explain` answers
/// for the policy document this run traverses.
fn prepare_studio_invocation(
    args: &mut AgentArgs,
    project_root: &mut String,
) -> Result<Option<burin_tui_engine::run_tape::StudioRun>> {
    // Invocation roots belong to the original workspace, even when Studio
    // moves the run to a captured or restored copy.
    crate::studio_run::normalize_read_roots(args, project_root)?;
    // A recording names its task up front, so review mode's default must be
    // settled first. A branch without a task reruns the baseline's instead.
    if args.mode.trim() == REVIEW_MODE
        && args.record_tape.is_some()
        && args.branch_from.is_none()
        && args
            .task
            .as_deref()
            .is_none_or(|task| task.trim().is_empty())
        && args.rest.join(" ").trim().is_empty()
    {
        args.task = Some(REVIEW_DEFAULT_TASK.trim().to_string());
    }
    crate::studio_run::start(args, project_root)
}

/// `project_explicit` says the caller named `project_root` (`--project`)
/// rather than defaulting to the current directory; the assistant only treats
/// a defaulted directory as a project when it is a repository.
pub fn run_agent(
    project_root: &str,
    project_explicit: bool,
    args: &AgentArgs,
    explicit_trust: Option<TrustLevel>,
) -> Result<Value> {
    if args.remove_unused_copies {
        burin_tui_engine::run_tape::remove_unused_copies()?;
        return Ok(serde_json::json!({ "ok": true }));
    }
    validate_agent_args(args)?;
    if let Some(preview) = crate::studio_run::preview(args, project_root)? {
        return Ok(preview);
    }
    let workspace = resolve_agent_workspace(project_root, project_explicit, args.assistant)?;
    let mut project_root = workspace.root.to_string_lossy().into_owned();
    let mut admitted_args = args.clone();
    let mut studio = prepare_studio_invocation(&mut admitted_args, &mut project_root)?;
    // A Studio run works in a copy, which has the trust of the project it was
    // copied from and not of the folder this command names.
    let explicit_trust = match &studio {
        Some(run) if run.is_trusted() => Some(TrustLevel::Trusted),
        Some(_) => explicit_trust.filter(|trust| *trust == TrustLevel::Untrusted),
        None => explicit_trust,
    };
    let args = &admitted_args;
    // Validate the hard stop before model/provider preflight or any workspace
    // mutation. A malformed cap must be the first refusal, not be hidden by a
    // later missing-key or server error.
    // One resolver for every surface: the machine-global `agent.spendingLimits`
    // block arms the default ceiling and explicit process overrides win over it.
    // Reading only the environment here left a user who capped spend in
    // `~/.burin/config.json` capped in the TUI and uncapped headless (bc#8376).
    let budget = BudgetConfig::resolve()?.with_command_line_cost(args.max_spend_usd);
    // The receipt is admitted, and resolved to the one absolute path every
    // later reader uses, before anything gathers context or writes beside it.
    // Shadowing `args` is what makes that structural: the pipeline input, the
    // context census, the staging file and the final assertion all read
    // `args.receipt`, so none of them can see the raw spelling.
    let admitted;
    let args = match args.receipt.as_deref() {
        Some(receipt) => {
            admitted = AgentArgs {
                receipt: Some(admit_review_receipt_path(
                    args,
                    budget,
                    &project_root,
                    receipt,
                )?),
                ..args.clone()
            };
            &admitted
        }
        None => args,
    };
    let raw_task = args
        .task
        .clone()
        .filter(|t| !t.trim().is_empty())
        .unwrap_or_else(|| args.rest.join(" ").trim().to_string());
    // `--from-pr` otherwise defaults to an agent-shaped instruction ("take the
    // smallest safe action"), which tells a reviewer to do the one thing review
    // mode has no tools for. Give review mode its own default instead, so the
    // task and the review system prompt ask for the same work.
    let raw_task = if raw_task.trim().is_empty() && args.mode.trim() == REVIEW_MODE {
        REVIEW_DEFAULT_TASK.trim().to_string()
    } else {
        raw_task
    };
    let issue_reference = args.from_issue.as_deref().or_else(|| {
        if args.from_pr.is_none() && args.from_diff.is_none() {
            burin_tui_util::github_issue_context::issue_url_task(&raw_task)
        } else {
            None
        }
    });
    let issue_context = issue_reference
        .map(|reference| {
            burin_tui_util::github_issue_context::build_agent_task(
                &project_root,
                reference,
                (args.from_issue.is_some() && !raw_task.trim().is_empty())
                    .then_some(raw_task.as_str()),
            )
        })
        .transpose()?;
    // Everything this run gathers by itself leaves the files out that the
    // person's path rules protect.
    let protected = burin_tui_engine::protected_paths(&project_root, explicit_trust);
    let pr_context = if let Some(source) = args.from_diff.as_deref() {
        // A local diff and a fetched pull request produce the same context
        // shape, so everything downstream — task, receipt, outcome — is
        // identical. Only the metadata schema differs, so a consumer can still
        // tell a local change from a reviewed pull request.
        Some(build_local_diff_task(&LocalDiffContextOptions {
            source: source.to_string(),
            base_task: Some(raw_task.clone()).filter(|task| !task.trim().is_empty()),
            max_diff_bytes: args.pr_context_max_diff_bytes,
            protected: protected.clone(),
        })?)
    } else if let Some(reference) = args.from_pr.as_deref() {
        Some(build_agent_task(
            &project_root,
            &GitHubPrContextOptions {
                reference: reference.to_string(),
                base_task: Some(raw_task.clone()).filter(|task| !task.trim().is_empty()),
                trigger_comment: args.trigger_comment.clone(),
                max_diff_bytes: args.pr_context_max_diff_bytes,
                protected: protected.clone(),
            },
        )?)
    } else {
        None
    };
    // Gathered once, before the turn, because it is a fact about the repository
    // rather than a fact about the model's progress through it. Doing it inside
    // the loop would re-shell `gh` on every relocation for an answer that
    // cannot have changed.
    let review_context =
        review_context::gather_for(args, pr_context.as_ref(), &project_root, &protected);
    write_review_context_census(args, review_context.as_ref());
    let task = pr_context
        .as_ref()
        .map(|context| context.task.clone())
        .or_else(|| issue_context.as_ref().map(|context| context.task.clone()))
        .unwrap_or(raw_task);
    if task.is_empty() {
        return Err(usage_err("agent requires a task (positional or --task)."));
    }
    let prior_findings = load_review_prior_findings(args, pr_context.as_ref())?;
    let timeouts = agent_turn_timeouts(args)?;

    // Apply local history retention before the engine opens the session
    // store. Skipped for `--dry-run`, which promises not to touch local state.
    if !args.dry_run {
        burin_tui_util::history_retention::sweep_project(
            &project_root,
            &burin_tui_util::history_retention::load(),
            std::time::SystemTime::now(),
        );
    }

    // Resolve the model + pre-flight the provider API key BEFORE spawning the
    // engine (#2 missing-key, #3 unknown-alias): a clear actionable failure here
    // beats a confusing empty/short-circuited turn after the engine is up.
    let llm_mock_mode = llm_mock_mode_from_args(args);
    let resolved = resolve_agent_model(&project_root, args.model.as_deref(), &llm_mock_mode)?;
    let reasoning_effort = ReasoningEffortRequest::resolve(args, &resolved);
    // A real turn against a llamacpp-resolved model needs llama-server up.
    // Fail fast with guidance instead of a low-level connect error mid-turn.
    // (Skipped for `--dry-run`, which never calls the model.)
    if !args.dry_run && llm_mock_mode.provider_io() {
        if let Some(refusal) = privacy_admission_refusal(
            std::path::Path::new(&project_root),
            &resolved.provider,
            &resolved.model_id,
            None,
        )? {
            // Classified as the in-session refusal is: Harn reports it under
            // the tool-policy class, and the run stops on policy.
            let class = burin_tui_session_core::TurnStopClass::ToolPolicyRejected;
            return Err(crate::command_error::CommandError::new(
                crate::exit::ERROR,
                json!({
                    "error": refusal.message,
                    "governing_rule": refusal.governing_rule,
                    "completed": false,
                    "outcome_kind": burin_tui_session_core::outcome_kind_for_stop(class),
                    "terminal_class": class.as_str(),
                    "stop_reason": "policy_blocked",
                }),
            )
            .into());
        }
        local_server::preflight(&project_root, &resolved.provider, &resolved.model_id).map_err(
            |message| {
                let automatic = args.model.is_none()
                    && burin_tui_util::model_catalog::ambient_model_pin().is_none();
                let suggestion = crate::model_resolve::unavailable_route_suggestion(
                    &project_root,
                    &resolved,
                    automatic,
                    burin_tui_util::model_catalog::RouteProbe::Unavailable,
                );
                let message = match suggestion {
                    Some(route) => crate::model_resolve::message_with_suggestion(&message, &route),
                    None => message,
                };
                usage_err(&message)
            },
        )?;
    }
    // One broker for every attempt, so a relocation retry's socket serves the
    // same ask ids its status already listed.
    let control_socket = args
        .control_socket
        .as_deref()
        .map(|path| ControlSocketSpec {
            path: PathBuf::from(path),
            asks: crate::control_asks::AskBroker::new(
                args.ask_timeout
                    .map(Duration::from_secs)
                    .unwrap_or(crate::control_asks::DEFAULT_ASK_TIMEOUT),
            ),
            controller_lifeline: args.exit_with_controller,
        });
    let policy = permission_policy_for(args.approve.as_deref(), control_socket.as_ref());
    let checkpoint = if args.checkpoint {
        Some(
            create_checkpoint(&project_root, "headless-agent")
                .map_err(|message| usage_err(&message))?,
        )
    } else {
        None
    };

    // CONCURRENT-AGENT RELOCATION (bc#6497). The start-gate can choose a
    // different working root but cannot move a running agent into one — the root
    // is canonicalized, bound to the ACP session, and handed to the host
    // responder before any pipeline code runs. So on `take_worktree` the gate
    // ends its turn immediately, before the first model call and before any tool
    // touches the shared checkout, and we re-enter here with the worktree as the
    // project root.
    //
    // At most one relocation per run. The bound is the relocation record itself,
    // so a second pivot cannot be admitted without first discarding the evidence
    // that the first one happened — the run can never ping-pong between trees.
    let mut relocation: Option<Value> = None;
    // Parse the declared control events ONCE, before the first attempt: a
    // malformed plan must fail the command outright rather than arm an empty
    // one and let the run read as a clean pass. Cloned per attempt so a
    // relocation retry re-arms the same controls instead of inheriting a plan
    // the previous attempt already drained.
    // Refuse an unbindable control-socket path HERE, next to the control-plan
    // parse and before the first attempt, for the same reason: an argument
    // mistake must fail the command outright rather than surface later as a
    // prepared-executor failure the operator has to decode.
    if let Some(socket) = args.control_socket.as_deref() {
        crate::control_socket::check_path(Path::new(socket))?;
    }
    let control_plan = match args.control_events.as_deref() {
        Some(raw) => crate::control_events::parse_control_events_arg(raw)
            .map_err(|error| anyhow::anyhow!("[usage] {error:#}"))?,
        None => crate::control_events::ControlPlan::default(),
    };
    let turn = loop {
        if let Some(studio) = studio.as_mut() {
            studio.await_session_close();
        }
        let turn_result = run_agent_turn(
            &project_root,
            &task,
            timeouts.inactivity,
            Some(timeouts.wall_clock),
            policy.clone(),
            AgentTurnRuntime {
                session_inputs: args.session_inputs.as_deref().map(PathBuf::from),
                command_policy: args.command_policy.clone(),
                sandbox_profile: args.sandbox_profile.clone(),
                read_roots: args.read_roots.clone(),
                agent_mode: args.mode.trim(),
                budget,
                provider: &resolved.provider,
                model: &resolved.model_id,
                tool_format: resolved.tool_format.as_deref(),
                model_context_window: resolved.effective_context_window(),
                dry_run: args.dry_run,
                llm_mock: llm_mock_mode.clone(),
                workspace_mode: workspace.mode,
                project_tools_enabled: workspace.project_tools_enabled,
                pipeline_input_overlay: merge_pipeline_input_overlays(
                    reasoning_effort.insert_into_pipeline_input(agent_pipeline_input_overlay(
                        args,
                        timeouts,
                        pr_context.as_ref(),
                        review_context.as_ref(),
                        prior_findings.as_ref(),
                    )),
                    workspace.pipeline_input_overlay(),
                ),
                approval_mode: approval_mode_for(args.approve.as_deref()),
                approval_resolver: approval_resolver_for(args.approve.as_deref()),
                explicit_workspace_trust: explicit_trust,
                control_events: control_plan.clone(),
                control_socket: control_socket.clone(),
                approval_available: approval_available_for(args.approve.as_deref()),
            },
        );
        if let Some(studio) = studio.as_mut() {
            studio.record_session_close(crate::engine_driver::session_close_outcome(&turn_result));
        }
        let turn = settle_prompt_turn(
            &project_root,
            &task,
            &resolved,
            Some(&reasoning_effort),
            turn_result,
        )?;
        let Some(destination) = relocation_target(&turn).filter(|_| relocation.is_none()) else {
            break turn;
        };
        // The pass that pivoted is over, so release the lease its claim re-homed
        // into the destination. Left in place it stays live (same pid, fresh
        // heartbeat) for the whole staleness window, and the re-entered run would
        // scan the worktree, find its own predecessor overlapping, and pivot
        // again out of the tree it was just sent to.
        burin_tui_host::release_presence_lease(
            Path::new(&destination.worktree),
            &destination.session_id,
        );
        relocation = Some(json!({
            "from": project_root,
            "to": destination.worktree,
            "pivoted_session_id": destination.session_id,
            "reason": "an overlapping live peer holds the files this task targets",
        }));
        project_root = destination.worktree;
    };
    let outcome = agent_turn_outcome_with_requirements(
        &turn,
        AgentTurnOutcomeRequirements {
            require_tool_call_events: args.require_tool_call_events,
            untrusted_workspace: workspace_trust_denies_mutations(&project_root, explicit_trust),
            workspace_authority: WorkspaceAuthority::current(),
        },
    );
    // Stdout is the JSON envelope; a person watching the terminal reads the
    // spend stop here instead of parsing it.
    if outcome.kind == Some("budget_exhausted") {
        if let Some(message) = outcome.error.as_deref() {
            eprintln!("burin: {message}");
        }
    }
    let mut value = agent_turn_to_value(&turn, &task);
    reasoning_effort.attach_request(&mut value);
    attach_workspace_mode(&mut value, workspace.mode);
    attach_peer_coordination_relocation(&mut value, relocation.as_ref());
    attach_agent_turn_outcome(&outcome, &mut value);
    if let Err(persistence_error) =
        attach_observability_artifacts(&project_root, &task, &turn, &resolved, &mut value)
    {
        if !agent_turn_command_succeeds(&outcome) {
            attach_observability_error(&mut value, &persistence_error);
            if let Some(error) = agent_turn_command_error(&outcome, value) {
                return Err(error.into());
            }
            unreachable!("an unsuccessful outcome always maps to a command error");
        }
        return Err(persistence_error);
    }
    // A dry run never calls a tool, so it cannot have written a receipt and
    // must not be judged as though it failed to.
    //
    // Nor did a turn that already stopped for a named reason "finish without
    // writing its receipt": it never reached the end. Judging it by the absent
    // receipt replaces a classified stop — `agent_timeout`, carrying
    // `inactivity_timeout_no_response` — with this guard's own usage error,
    // which is a bare message rather than a `CommandError`, so the runner
    // discards the whole envelope and re-tags it as the `loop_exit_untagged`
    // catch-all. The named stop IS the cause and the missing receipt is its
    // consequence, so let the classified outcome below report it.
    //
    // What the guard exists for is untouched: a turn that completed and simply
    // never called `emit_review` has no outcome kind, and is still refused
    // here rather than read as a clean review.
    if args.mode.trim() == REVIEW_MODE && !args.dry_run {
        assert_review_receipt(
            args.receipt.as_deref().unwrap_or_default(),
            &mut value,
            outcome.kind,
        )?;
    }
    attach_github_trigger_context(
        &mut value,
        pr_context
            .as_ref()
            .map(|context| &context.metadata)
            .or_else(|| issue_context.as_ref().map(|context| &context.metadata)),
    );
    attach_checkpoint_artifact(&mut value, checkpoint.as_ref());
    if let Some(studio) = studio.as_mut() {
        let cost_usd = value["usage"]["total_cost_usd"].as_f64();
        studio.note_tool_events(&value["tool_call_events"]);
        value["studio"] = studio.finish(cost_usd);
    }
    if let Some(error) = agent_turn_command_error(&outcome, value.clone()) {
        return Err(error.into());
    }
    Ok(value)
}

/// Where a `take_worktree` verdict wants this run to go.
struct RelocationTarget {
    worktree: String,
    /// The identity the pivoting pass claimed under, whose lease now sits in the
    /// destination and must be released before re-entry.
    session_id: String,
}

/// Read the start-gate's own verdict off the settled turn.
///
/// Keyed on the gate receipt rather than on lease files or the presence of a
/// worktree on disk: those are the pivot's BOOKKEEPING and are equally present
/// when the pivot did nothing, which is exactly how this defect went unnoticed
/// (bc#6497). A relocation needs both a destination and the identity to release,
/// so a receipt missing either is not actionable and the run proceeds in place.
fn relocation_target(turn: &AgentTurn) -> Option<RelocationTarget> {
    let receipt = turn.peer_coordination.as_ref()?;
    // Through the owning enum, never a literal of our own: `Verdict` is the one
    // place these spellings are defined, so a renamed verdict is a compile error
    // here instead of a comparison that silently stops matching and quietly
    // reinstates the bug this whole change exists to fix.
    let verdict = receipt
        .get("verdict")
        .and_then(Value::as_str)
        .and_then(Verdict::from_wire)?;
    if verdict != Verdict::TakeWorktree {
        return None;
    }
    let worktree = receipt
        .get("worktree_path")
        .and_then(Value::as_str)
        .filter(|path| !path.is_empty())?;
    let session_id = receipt
        .get("session_id")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())?;
    Some(RelocationTarget {
        worktree: worktree.to_string(),
        session_id: session_id.to_string(),
    })
}

/// Publish a relocation on the run envelope.
///
/// A pivoted agent writes to a worktree the user never asked for, so the run has
/// to say where its work went or the work is simply lost to them. Present only
/// when a relocation actually happened.
fn attach_peer_coordination_relocation(value: &mut Value, relocation: Option<&Value>) {
    let (Some(object), Some(relocation)) = (value.as_object_mut(), relocation) else {
        return;
    };
    object.insert(
        "peer_coordination_relocation".to_string(),
        relocation.clone(),
    );
}

fn resolve_agent_workspace(
    project_root: &str,
    project_explicit: bool,
    assistant: bool,
) -> Result<WorkspaceSelection> {
    let workspace = if assistant {
        WorkspaceSelection::resolve_assistant(project_explicit.then(|| Path::new(project_root)))?
    } else {
        WorkspaceSelection {
            mode: WorkspaceMode::Project,
            root: PathBuf::from(project_root),
            project_tools_enabled: true,
        }
    };
    // Headless bypasses TUI startup. This is its open/use boundary, before
    // any in-process policy evaluation, including an agent run with no tools.
    let _ = burin_tui_permissions::discover_worktree_trust(&workspace.root.to_string_lossy());
    Ok(workspace)
}

/// Publish the workspace the run actually used.
///
/// The envelope already carries `session_mode_id`, but that is the ACP
/// autonomy mode — `ask`/`architect`/`code`/`shadow` — and `code` is the
/// correct, unchanging answer for every headless agent run. A consumer asking
/// the different question "was this an assistant session?" had no field to
/// read and mistook the autonomy mode for one (#6254). The two are separate
/// axes, so the envelope states both.
fn attach_workspace_mode(value: &mut Value, mode: WorkspaceMode) {
    if let Some(object) = value.as_object_mut() {
        object.insert(
            "workspace_mode".to_string(),
            Value::String(mode.as_str().to_string()),
        );
    }
}

fn attach_github_trigger_context(value: &mut Value, metadata: Option<&Value>) {
    let Some(metadata) = metadata else {
        return;
    };
    if let Some(object) = value.as_object_mut() {
        object.insert("github_trigger".to_string(), metadata.clone());
    }
}

fn attach_checkpoint_artifact(value: &mut Value, checkpoint: Option<&GitCheckpoint>) {
    let Some(checkpoint) = checkpoint else {
        return;
    };
    if let Some(object) = value.as_object_mut() {
        object.insert("git_checkpoint".to_string(), checkpoint_value(checkpoint));
    }
}

/// Resolve the `(inactivity_bound, wall_clock_budget)` pair for an agent turn.
///
/// The wall clock is the total budget (`--timeout`, else
/// [`DEFAULT_TURN_TIMEOUT_SECS`]). The inactivity bound is a SEPARATE, shorter
/// liveness window (`--inactivity-timeout`, else [`DEFAULT_INACTIVITY_TIMEOUT_SECS`]),
/// re-armed on every frame, that fails a frameless stall fast instead of burning
/// the full budget. The two were previously collapsed onto a single value, which
/// made the inactivity guard unreachable for any budget >= the inactivity
/// default: `remaining_wall <= prompt_turn_timeout` held from t=0, so every wait
/// was labeled `wall_clock_timeout`.
///
/// The inactivity bound is clamped to `min(requested, wall_clock)`: for tiny
/// budgets it equals the wall clock (the wall is then the fast-fail, behavior
/// identical to before); only larger budgets get the real decouple, where
/// inactivity < wall.
fn agent_turn_timeouts(args: &AgentArgs) -> Result<AgentTurnTimeouts> {
    let wall_clock_secs = args.timeout.unwrap_or(DEFAULT_TURN_TIMEOUT_SECS);
    if wall_clock_secs == 0 {
        return Err(usage_err("agent --timeout must be a positive integer."));
    }
    if wall_clock_secs > MAX_HARN_TIMEOUT_SECS {
        return Err(usage_err(&format!(
            "agent --timeout must be at most {MAX_HARN_TIMEOUT_SECS} seconds so it fits Harn's signed-millisecond boundary."
        )));
    }
    // Zero is rejected here for the same reason `--timeout` rejects it, and the
    // drain is why it now matters: a zero window makes every receive time out
    // the instant it is armed, so a turn with a tool call still outstanding
    // re-arms in a tight loop and spends the whole wall budget at full CPU
    // instead of waiting for the frame. One validation at the seam that owns
    // the shape, rather than a positive-bound guard inside the loop that would
    // hold a second copy of the same rule.
    if args.inactivity_timeout == Some(0) {
        return Err(usage_err(
            "agent --inactivity-timeout must be a positive integer.",
        ));
    }
    let requested_inactivity_secs = args
        .inactivity_timeout
        .unwrap_or(DEFAULT_INACTIVITY_TIMEOUT_SECS);
    let inactivity_secs = requested_inactivity_secs.min(wall_clock_secs);
    debug_assert!(
        inactivity_secs <= wall_clock_secs,
        "inactivity bound ({inactivity_secs}s) must not exceed wall budget ({wall_clock_secs}s)"
    );
    Ok(AgentTurnTimeouts {
        inactivity: Duration::from_secs(inactivity_secs),
        wall_clock: Duration::from_secs(wall_clock_secs),
        wall_clock_ms: i64::try_from(wall_clock_secs * 1_000)
            .expect("validated Harn timeout fits i64 milliseconds"),
        deadline_source: if args.timeout.is_some() {
            AgentDeadlineSource::Explicit
        } else {
            AgentDeadlineSource::Default
        },
    })
}

fn validate_agent_args(args: &AgentArgs) -> Result<()> {
    // Refuse an unrecognized `--approve` rather than resolving it. Falling back
    // to `auto`, which `ApprovalMode::parse` does, turns a typo in the strictest
    // rung into the most permissive rule set the product has, silently.
    if let Some(requested) = args.approve.as_deref().map(str::trim) {
        if !requested.is_empty() {
            // This build installs every answerer represented by the ladder.
            // Validation and help render the same inventory, so an accepted
            // spelling cannot be advertised and then refused later.
            if approval_rung(requested).is_none() {
                let message = format!(
                    "agent --approve={requested} is not an approval rung; supported: {}.",
                    approval_rung_names().join(" | ")
                );
                return Err(usage_err(&message));
            }
        }
    }
    let mode = args.mode.trim();
    if !SERVED_AGENT_MODES.contains(&mode) {
        return Err(usage_err(&format!(
            "agent --mode={} is not wired in the Rust headless surface yet; supported modes: {}.",
            args.mode,
            SERVED_AGENT_MODES.join(" | ")
        )));
    }
    // Review mode's whole deliverable is the receipt, so refuse the run at the
    // command boundary rather than after a paid model turn that has nowhere to
    // put its findings.
    if mode == REVIEW_MODE && args.receipt.as_deref().unwrap_or("").trim().is_empty() {
        return Err(usage_err(
            "agent --mode=review requires --receipt <PATH>: the findings receipt is the mode's output.",
        ));
    }
    if mode != REVIEW_MODE && args.receipt.is_some() {
        return Err(usage_err(
            "agent --receipt is only meaningful with --mode=review; no other mode writes one.",
        ));
    }
    validate_review_input_args(args)
}

/// What review mode is asked to do when the operator names no task of their own.
/// Prompt prose lives in the pipelines' prompt assets, not in Rust.
const REVIEW_DEFAULT_TASK: &str = include_str!(
    "../../../../../Sources/BurinCore/Resources/pipelines/mode/review-default-task.harn.prompt"
);

/// The review mode word. One spelling, shared by the validator, the pipeline
/// input, and the receipt assertion, so the three cannot drift apart.
/// Record the gathered review input beside the review receipt.
///
/// Its own artifact rather than a field of `review.json` because it is a fact
/// about the gathered input, not about the findings. Harn records what the
/// prompt actually carried in `context_assembly.review_context`; this earlier
/// census records what the native gatherer supplied before rendering limits.
///
/// A failure here is never fatal. Losing the census costs an operator an
/// explanation; refusing the review would cost them the review.
fn write_review_context_census(args: &AgentArgs, review_context: Option<&Value>) {
    let (Some(context), Some(receipt)) = (review_context, args.receipt.as_deref()) else {
        return;
    };
    let Some(parent) = std::path::Path::new(receipt).parent() else {
        return;
    };
    let census = json!({
        "schema": "burin.review_context_census.v1",
        "stage": "gathered",
        "sections": review_repo_context::census(context),
    });
    let path = parent.join("context.json");
    if let Ok(text) = serde_json::to_string_pretty(&census) {
        let _ = std::fs::write(&path, text);
    }
}

const REVIEW_MODE: &str = "review";

/// The modes this surface forwards to Harn.
///
/// Harn's `normalize_mode` is the owner of what a mode word means; this list
/// only records which of them the headless command line has been taught to
/// pass through. It is deliberately not a second definition of mode behavior.
///
/// It matters that `normalize_mode` falls back to `agent` for a word it does
/// not recognize: without this gate a typo would run an ordinary agent turn
/// and report success. See `assert_review_receipt` for the second half of that
/// defense, which checks what actually ran rather than what was asked for.
const SERVED_AGENT_MODES: [&str; 2] = ["agent", REVIEW_MODE];

/// Prove the review actually happened, rather than that the command exited 0.
///
/// This exists because two separate failures are invisible from the outside and
/// both look exactly like a clean review.
///
/// The first is the mode fallback. Harn's `normalize_mode` returns `agent` for
/// any word it does not recognize, so `--mode reveiw` would run an ordinary
/// agent turn, produce no receipt, and exit successfully. The receipt names the
/// mode that ran, so comparing it against the mode that was requested turns
/// that silent substitution into a failure.
///
/// The second is the empty result. A review whose model never called
/// `emit_review` writes no file at all, which is not the same fact as a review
/// that found nothing — and an absent file must never be read as the latter.
///
/// So the check is: the file exists, it parses, it declares the review schema,
/// and it says it was produced by the mode we asked for.
///
/// `stopped_as` is the turn's already-classified outcome kind, and a turn that
/// carries one is not judged here at all. Such a turn did not "finish without
/// writing its receipt" — it never reached the end, and the stop is why. Judging
/// it by the absent receipt replaced a named stop (`agent_timeout`, carrying
/// `inactivity_timeout_no_response`) with this function's usage error, which is
/// a bare message rather than a `CommandError`: the runner discards the envelope
/// and re-tags it as the `loop_exit_untagged` catch-all, so the one field naming
/// the cause never reaches the reader. The classified outcome reports it instead.
fn assert_review_receipt(path: &str, value: &mut Value, stopped_as: Option<&str>) -> Result<()> {
    if stopped_as.is_some() {
        return Ok(());
    }
    let raw = std::fs::read_to_string(path).map_err(|error| {
        usage_err(&format!(
            "--mode=review finished without writing its receipt to {path} ({error}). \
             The run produced no findings artifact, which is NOT the same as a clean review.\n\
             What the turn did say:\n{}",
            turn_evidence(value)
        ))
    })?;
    let receipt: Value = serde_json::from_str(&raw).map_err(|error| {
        usage_err(&format!(
            "the review receipt at {path} is not valid JSON: {error}"
        ))
    })?;
    // The receipt's SCHEMA VERSION is not re-checked here, deliberately.
    //
    // `lib/runtime/review-receipt.harn` writes that string and validates the
    // document's meaning. A copy of it baked into this binary is a second
    // owner of one contract, and the two sit on different commits by design:
    // a review may run the merge base's binary against the head's pipelines,
    // so a head that bumps the version on the pipeline side alone would be
    // refused by every open pull request at once, with an error naming the
    // receipt path rather than the version that differed.
    //
    // What this host legitimately resolves is still checked below: that the
    // run executed as a review at all. A receipt from some other pipeline
    // fails that, and it fails it with an error that explains itself.
    let ran_as = receipt
        .get("mode")
        .and_then(Value::as_str)
        .unwrap_or_default();
    if ran_as != REVIEW_MODE {
        return Err(usage_err(&format!(
            "--mode=review was requested but the receipt at {path} says the run executed as {ran_as:?}. \
             Harn normalized the mode to something else, so this run reviewed nothing."
        )));
    }
    if let Value::Object(map) = value {
        map.insert(
            "review_receipt".to_string(),
            json!({"path": path, "receipt": receipt}),
        );
    }
    Ok(())
}

/// Say so when the terminal record contradicts itself.
///
/// Harn reports three fields about how a turn ended and they can disagree.
/// bc#8770 sealed with `kind: "policy_budget"`, `reason: "natural"` and
/// `terminal_class: "generic_throw"` at 29 iterations against an opening
/// grant of 36 — a budget cut, a natural finish and a thrown exception, all
/// claimed at once, none of them the whole answer. A reader handed those three
/// silently picks whichever matches their hypothesis; the first reader here
/// spent an hour on the budget because `kind` named it.
///
/// This does not reconcile them, because Harn owns what they mean. It only
/// refuses to present a contradiction as though it were a finding, and says
/// which fields disagree so the next reader starts from the right question.
fn terminal_disagreement(value: &Value) -> String {
    let terminal = value.get("terminal");
    let kind = terminal
        .and_then(|t| t.get("kind"))
        .and_then(Value::as_str)
        .unwrap_or_default();
    let reason = terminal
        .and_then(|t| t.get("reason"))
        .and_then(Value::as_str)
        .unwrap_or_default();
    let class = value
        .get("terminal_class")
        .and_then(Value::as_str)
        .unwrap_or_default();
    // A throw and a policy stop are different mechanisms, and `natural` is not
    // a cut. Only these combinations are contradictions; everything else is a
    // terminal saying one thing in more than one vocabulary.
    let thrown = class.contains("throw");
    let policy_named = !kind.is_empty() && kind != "natural";
    if !(thrown && (policy_named || reason == "natural")) {
        return String::new();
    }
    format!(
        " (CONTRADICTORY: kind={kind:?} and reason={reason:?} describe a policy stop \
         while terminal_class={class:?} describes a thrown exception; the cause is \
         UNKNOWN from this record alone, so do not read any one of them as the answer)"
    )
}

/// What the turn actually produced, for a receipt failure to quote.
///
/// A refusal that replaces the envelope with its own message leaves the
/// operator with no way to see why the model never emitted a review. The
/// diagnosis is almost always in the assistant's own last words, so the
/// failure carries them rather than discarding them.
fn turn_evidence(value: &Value) -> String {
    let terminal = value
        .get("terminal")
        .map(|t| t.to_string())
        .unwrap_or_else(|| "(none)".to_string());
    let usage = value.get("usage");
    // WITH COUNTS. This used to sort and dedup the names, which turned the one
    // fact that explains a livelock into its opposite: bc#8770 called
    // `emit_review` twenty-one times and was refused every time, and this line
    // reported `tools_used=[emit_review, look, run, search]` — indistinguishable
    // from a review that reached for the terminal once and had bad luck at the
    // end. A reader cannot tell "tried once" from "tried twenty-one times"
    // without the count, and those are different defects.
    let mut counts: std::collections::BTreeMap<String, usize> = std::collections::BTreeMap::new();
    for name in value
        .get("tool_call_events")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|e| e.get("tool_name").or_else(|| e.get("name")))
        .filter_map(Value::as_str)
    {
        *counts.entry(name.to_string()).or_default() += 1;
    }
    let tool_names: Vec<String> = counts
        .iter()
        .map(|(name, count)| {
            if *count > 1 {
                format!("{name} x{count}")
            } else {
                name.clone()
            }
        })
        .collect();
    let facts = format!(
        "tools_used=[{}]\nterminal={terminal}{} iterations={} llm_calls={} tool_calls={}",
        tool_names.join(", "),
        terminal_disagreement(value),
        usage
            .and_then(|u| u.get("iteration_attempts"))
            .unwrap_or(&Value::Null),
        usage
            .and_then(|u| u.get("llm_calls"))
            .unwrap_or(&Value::Null),
        value
            .get("tool_call_events")
            .and_then(Value::as_array)
            .map(|a| a.len())
            .unwrap_or(0),
    );
    let text = value
        .get("assistant_text")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();
    if text.is_empty() {
        return format!("{facts}\n(the turn produced no assistant text at all)");
    }
    let text = &format!("{facts}\n{text}")[..];
    let mut excerpt: String = text.chars().take(2500).collect();
    if text.chars().count() > 2500 {
        excerpt.push_str("\n… (truncated)");
    }
    excerpt
}

/// `scan` — drive a workspace scan through the in-process engine.
///
/// The TS surface shelled `harn scan` (a pipeline). The native engine path here
/// runs the agent pipeline with a scan-oriented prompt so it shares the
/// in-process engine seam; richer scan-specific wiring (a dedicated scan
/// pipeline / `host_call` topology) is a follow-up. We surface the engine trace
/// directly so callers see the round-trip even when no model is wired.
pub fn run_scan(project_root: &str) -> Result<Value> {
    // Share the real-responder driver: a null responder gives the scan prompt a
    // null project root + fs, so it short-circuits exactly like `agent` did.
    // Resolve the default model (scan has no `--model` flag) and auto-approve so the
    // scan-oriented pipeline can read/list/scan without an interactive prompt.
    let resolved = resolve_model_route(project_root, None)?;
    // One resolver for every surface: the machine-global `agent.spendingLimits`
    // block arms the default ceiling and explicit process overrides win over it.
    // Reading only the environment here left a user who capped spend in
    // `~/.burin/config.json` capped in the TUI and uncapped headless (bc#8376).
    let budget = BudgetConfig::resolve()?;
    local_server::preflight(project_root, &resolved.provider, &resolved.model_id)
        .map_err(|message| usage_err(&message))?;
    let task = "Scan this workspace and summarize its structure.";
    let turn = settle_prompt_turn(
        project_root,
        task,
        &resolved,
        None,
        run_agent_turn(
            project_root,
            task,
            Duration::from_secs(SCAN_TIMEOUT_SECS),
            Some(Duration::from_secs(SCAN_TIMEOUT_SECS)),
            PermissionPolicy::AutoApprove,
            AgentTurnRuntime {
                session_inputs: None,
                command_policy: None,
                // `scan` has no command-line override. It follows the shared
                // user setting and otherwise keeps the confined default.
                sandbox_profile: None,
                read_roots: Vec::new(),
                // `scan` is not an agent mode, so it claims no mode default.
                agent_mode: "",
                // `scan` is a bounded read of the checkout, not a turn somebody
                // supervises; it exposes no control endpoint.
                control_socket: None,
                budget,
                provider: &resolved.provider,
                model: &resolved.model_id,
                tool_format: resolved.tool_format.as_deref(),
                model_context_window: resolved.effective_context_window(),
                dry_run: false,
                llm_mock: LlmMockMode::Off,
                workspace_mode: WorkspaceMode::Project,
                project_tools_enabled: true,
                pipeline_input_overlay: Map::new(),
                approval_mode: ApprovalMode::Auto,
                // The scan helper is a single-shot internal run with no
                // operator and no reviewer; nothing reaches `ask` under `Auto`.
                approval_resolver: ApprovalResolver::Host,
                explicit_workspace_trust: None,
                // Internal single-shot helper run; no operatorcontrols.
                control_events: Default::default(),
                approval_available: true,
            },
        ),
    )?;
    let mut value = agent_turn_to_value(&turn, task);
    attach_workspace_mode(&mut value, WorkspaceMode::Project);
    attach_observability_artifacts(project_root, task, &turn, &resolved, &mut value)?;
    if !turn.completed {
        return Err(anyhow::anyhow!(incomplete_message(
            &turn,
            AgentTurnOutcomeRequirements {
                untrusted_workspace: workspace_trust_denies_mutations(project_root, None),
                workspace_authority: WorkspaceAuthority::current(),
                ..Default::default()
            },
        )));
    }
    Ok(value)
}

#[cfg(test)]
#[path = "engine/tests.rs"]
mod tests;
