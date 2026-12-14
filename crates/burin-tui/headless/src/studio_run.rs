//! `agent --record-tape` / `--branch-from`: the headless front of an Agent
//! Studio run. The engine owns the run itself (`burin_tui_engine::run_tape`);
//! this maps the flags onto it and moves the agent into the run's workspace.

use std::path::{Path, PathBuf};

use anyhow::{bail, Result};
use burin_tui_engine::run_tape::{plan_branch, RunFlags, StudioRequest, StudioRun, StudioRunFile};
use clap::ValueEnum;

use crate::cli::{AgentArgs, ReasoningEffort};

/// Arm a Studio run when the flags ask for one. On return `project_root` is
/// the run's working copy, and a branch carries the baseline's task, model,
/// mode and run flags.
pub(crate) fn start(args: &mut AgentArgs, project_root: &mut String) -> Result<Option<StudioRun>> {
    let request = studio_request(args);
    if request.is_empty() {
        return Ok(None);
    }
    if let Some(from) = request.branch_from.as_deref() {
        inherit_baseline(args, &StudioRunFile::load(from)?)?;
    }
    let task = args
        .task
        .clone()
        .filter(|task| !task.trim().is_empty())
        .or_else(|| Some(args.rest.join(" ")).filter(|task| !task.trim().is_empty()));
    let run = StudioRun::start(
        &request,
        Path::new(project_root.as_str()),
        task.as_deref(),
        args.model.as_deref(),
        args.mode.trim(),
        &run_flags(args),
    )?;
    if task.is_none() {
        args.task = run.baseline_task().map(str::to_string);
    }
    *project_root = run.workspace_root().to_string_lossy().into_owned();
    Ok(Some(run))
}

/// A Studio dry run plans from retained evidence and leaves both the saved
/// working copy and the run directory untouched.
pub(crate) fn preview(args: &AgentArgs, project_root: &str) -> Result<Option<serde_json::Value>> {
    if !args.dry_run || args.branch_from.is_none() {
        return Ok(None);
    }
    let request = studio_request(args);
    let baseline = StudioRunFile::load(request.branch_from.as_deref().expect("branch preview"))?;
    let mut admitted = args.clone();
    normalize_read_roots(&mut admitted, project_root)?;
    inherit_baseline(&mut admitted, &baseline)?;
    let planned = plan_branch(&request)?;
    Ok(Some(serde_json::json!({
        "schema": "burin.studio_branch_plan.v1",
        "planned": planned,
        "task": baseline.task,
        "model": baseline.model,
    })))
}

pub(crate) fn normalize_read_roots(args: &mut AgentArgs, project_root: &str) -> Result<()> {
    args.read_roots = args
        .read_roots
        .iter()
        .map(|raw| {
            burin_tui_permissions::permission_policy::resolve_external_read_root(
                Path::new(project_root),
                raw,
            )
            .map_err(|error| {
                burin_tui_util::harn_driver::usage_err(&format!("--read-root: {error}"))
            })
        })
        .collect::<Result<Vec<_>>>()?;
    args.read_roots.sort();
    args.read_roots.dedup();
    Ok(())
}

fn studio_request(args: &AgentArgs) -> StudioRequest {
    StudioRequest {
        record: args.record_tape.as_deref().map(absolute),
        branch_from: args.branch_from.as_deref().map(absolute),
        prompt_edits: args.prompt_edits.as_deref().map(absolute),
        live_after: args.live_after,
    }
}

fn run_flags(args: &AgentArgs) -> RunFlags {
    RunFlags {
        verify_command: args.verify_command.clone(),
        required_checks: args.required_checks.clone(),
        needs_link: args.needs_link,
        goal: args.goal.clone(),
        goal_acceptance: args.goal_acceptance.clone(),
        approve: args.approve.clone(),
        sandbox_profile: args.sandbox_profile.clone(),
        read_roots: args.read_roots.clone(),
        command_policy: args.command_policy.clone(),
        no_web: args.no_web,
        thinking: args.thinking,
        effort: args
            .effort
            .and_then(|effort| effort.to_possible_value())
            .map(|value| value.get_name().to_string()),
        smart_model: args.smart_model.clone(),
        smart_provider: args.smart_provider.clone(),
        smart_tool_format: args.smart_tool_format.clone(),
    }
}

/// A branch reruns the recorded run, so every input it leaves unset comes from
/// the recording, and one it sets differently is refused before any model
/// call: the replayed prefix would diverge at its first request anyway.
fn inherit_baseline(args: &mut AgentArgs, baseline: &StudioRunFile) -> Result<()> {
    let recorded = &baseline.flags;
    inherit(&mut args.model, &baseline.model, "--model")?;
    if args.mode.trim() == crate::cli_agent::DEFAULT_MODE {
        args.mode = baseline.mode.clone();
    } else if args.mode.trim() != baseline.mode {
        bail!(conflict("--mode", &args.mode, Some(&baseline.mode)));
    }
    inherit(
        &mut args.verify_command,
        &recorded.verify_command,
        "--verify-command",
    )?;
    inherit(&mut args.needs_link, &recorded.needs_link, "--needs-link")?;
    inherit(&mut args.goal, &recorded.goal, "--goal")?;
    inherit(
        &mut args.goal_acceptance,
        &recorded.goal_acceptance,
        "--goal-acceptance",
    )?;
    inherit(&mut args.approve, &recorded.approve, "--approve")?;
    inherit(
        &mut args.sandbox_profile,
        &recorded.sandbox_profile,
        "--sandbox-profile",
    )?;
    inherit(
        &mut args.command_policy,
        &recorded.command_policy,
        "--command-policy",
    )?;
    inherit(
        &mut args.smart_model,
        &recorded.smart_model,
        "--smart-model",
    )?;
    inherit(
        &mut args.smart_provider,
        &recorded.smart_provider,
        "--smart-provider",
    )?;
    inherit(
        &mut args.smart_tool_format,
        &recorded.smart_tool_format,
        "--smart-tool-format",
    )?;
    for (set, recorded, flag) in [
        (&mut args.read_roots, &recorded.read_roots, "--read-root"),
        (
            &mut args.required_checks,
            &recorded.required_checks,
            "--required-check",
        ),
    ] {
        if set.is_empty() {
            set.clone_from(recorded);
        } else if *set != *recorded {
            bail!(conflict(flag, &*set, Some(recorded)));
        }
    }
    for (set, recorded, flag) in [
        (&mut args.no_web, recorded.no_web, "--no-web"),
        (&mut args.thinking, recorded.thinking, "--thinking"),
    ] {
        if *set && !recorded {
            bail!(conflict(flag, &true, Some(&false)));
        }
        *set = recorded;
    }
    let mut effort = run_flags(args).effort;
    inherit(&mut effort, &recorded.effort, "--effort")?;
    args.effort = effort
        .as_deref()
        .map(|name| ReasoningEffort::from_str(name, false))
        .transpose()
        .map_err(|error| anyhow::anyhow!("the recording's --effort: {error}"))?;
    Ok(())
}

fn inherit<T: Clone + PartialEq + std::fmt::Debug>(
    set: &mut Option<T>,
    recorded: &Option<T>,
    flag: &str,
) -> Result<()> {
    match set {
        None => *set = recorded.clone(),
        Some(value) if Some(&*value) != recorded.as_ref() => {
            bail!(conflict(
                flag,
                value,
                recorded.as_ref().map(|r| r as &dyn std::fmt::Debug)
            ))
        }
        Some(_) => {}
    }
    Ok(())
}

fn conflict(
    flag: &str,
    given: &dyn std::fmt::Debug,
    recorded: Option<&dyn std::fmt::Debug>,
) -> String {
    let recorded = recorded.map_or_else(|| "none".to_string(), |value| format!("{value:?}"));
    format!(
        "{flag} {given:?} differs from the recording's {recorded}. A branch reruns the recorded \
         run with its flags; leave {flag} out, or record a new run with it"
    )
}

fn absolute(path: &str) -> PathBuf {
    let path = PathBuf::from(path);
    if path.is_absolute() {
        path
    } else {
        std::env::current_dir().map_or(path.clone(), |cwd| cwd.join(path))
    }
}
