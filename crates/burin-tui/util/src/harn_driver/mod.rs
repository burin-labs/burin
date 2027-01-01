//! Harn-delegating subcommand driver (#1379, exploiting #1331's "thin
//! `harn`-exec shim" AC).
//!
//! The TS surface had two ways to reach `harn` for the non-engine subcommands,
//! both in `tui/src/util/harn-cli.ts` + `tui/src/headless/harn-cli-invocation.ts`:
//!
//! - **pipeline** ([`run_pipeline`]) — `harn run <pipeline.harn> -- <args>` with
//!   a `BURIN_PIPELINE_INPUT_JSON` env carrying the structured pipeline input,
//!   then unwrap the `--json` envelope into its inner `data`. Used by `context`,
//!   `eval`, `import`, `learn`, `librarian`, `pr-monitor`, `repo-hud`, `setup`,
//!   `teardown`, `path-metadata`, and `subagents`. The pipeline path for
//!   a subcommand comes from the dispatch manifest ([`pipeline_for`]), the Rust
//!   port of `tui/src/headless/pipeline-dispatch.ts`.
//! - **native** ([`run_native`]) — `harn <args>` directly (no pipeline wrapper),
//!   parsing stdout as JSON. Used by `repl`, `persona`, `merge-captain`, and
//!   `agents` (which the TS surface routed through `harn persona`).
//!
//! Both replace the TS NDJSON envelope with a direct `serde_json::Value` return,
//! matching the rest of the Rust headless surface.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Map, Value};

use crate::paths::{harn_run_dir, prepare_harn_state_dir};
use crate::runtime_package::RuntimePackage;
use crate::{model_catalog::ProviderCatalog, provider_env};

#[derive(Clone, Copy)]
enum ProjectAccess<'a> {
    ReadOnly(ReadOnlyState<'a>),
    WriteDefaultState,
}

#[derive(Clone, Copy)]
enum ReadOnlyState<'a> {
    AmbientOrProjectDefault,
    CallerOwned(&'a Path),
}

impl ProjectAccess<'_> {
    fn project_write_root<'a>(&self, project_root: &'a Path) -> Option<&'a Path> {
        matches!(self, Self::WriteDefaultState).then_some(project_root)
    }

    fn state_dir(&self, project_root: &Path) -> PathBuf {
        match self {
            Self::ReadOnly(ReadOnlyState::CallerOwned(state_dir)) => state_dir.to_path_buf(),
            Self::ReadOnly(ReadOnlyState::AmbientOrProjectDefault) | Self::WriteDefaultState => {
                prepare_harn_state_dir(project_root)
            }
        }
    }
}

/// What a delegated run may touch: the project, and for the memory run alone
/// the user-scope memory store's own directory.
#[derive(Clone, Copy)]
struct RunAccess<'a> {
    project: ProjectAccess<'a>,
    user_store_write_root: Option<&'a Path>,
}

impl<'a> From<ProjectAccess<'a>> for RunAccess<'a> {
    fn from(project: ProjectAccess<'a>) -> Self {
        Self {
            project,
            user_store_write_root: None,
        }
    }
}

pub use crate::harn_json::{parse_harn_json_payload, unwrap_harn_envelope};

mod binary;
mod child;
mod invocation;
mod model_runtime;
mod workspace_service;

// One driver, four responsibilities: shaping an invocation, locating the
// binary, reading workspace-daemon facts, and running the process. The
// public surface stays flat so callers keep addressing `harn_driver::*`.
pub use binary::{
    find_harn_binary, find_pipeline_harn_binary, linked_harn_requested, propagate_linked_harn,
    register_linked_harn, resolve_harn_binary, HarnBinary, PipelineHarnMismatch,
    ResolvedHarnBinary, LINKED_HARN_ENV,
};
pub use child::{
    drain, install_child_runner, run_harn_child, run_harn_child_with, spawn_harn_child,
    spawn_harn_child_with, ChildRunner, LaunchCredentials, ModelPipelineInvocation,
    ModelPipelineRunner, StreamingChild,
};
pub use invocation::{
    agents_native_args, env_pipeline_args, memory_action_writes, merge_captain_native_args,
    parse_path_metadata_data, persona_native_args, pipeline_for, pipeline_input_for_subcommand,
    pipeline_launch_credentials, pipeline_timeout, pr_monitor_pipeline_args, repl_native_args,
    usage_err, NativeActionAlias, MERGE_CAPTAIN_ALIASES,
};
pub use model_runtime::CapturedModelRuntime;
pub use workspace_service::{
    context_pipeline_input, daemon_log_excerpt, render_lsp_status,
    render_lsp_status_from_workspace, runtime_diagnostics_input, workspace_service_status,
};

use invocation::{args_request_json, ensure_json_flag, pipeline_input};

/// Process-local pointer to a deterministic Harn LLM replay document.
pub const LLM_MOCK_REPLAY_PATH_ENV: &str = "BURIN_LLM_MOCK_PATH";

fn extract_llm_mock_replay_arg(args: &[String]) -> Result<(Vec<String>, Option<PathBuf>)> {
    let mut forwarded = Vec::with_capacity(args.len());
    let mut replay = None;
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        let value = if arg == "--llm-mock" {
            index += 1;
            Some(
                args.get(index)
                    .filter(|value| !value.trim().is_empty())
                    .ok_or_else(|| anyhow!("--llm-mock requires a fixture path"))?
                    .clone(),
            )
        } else if let Some(value) = arg.strip_prefix("--llm-mock=") {
            if value.trim().is_empty() {
                return Err(anyhow!("--llm-mock requires a fixture path"));
            }
            Some(value.to_owned())
        } else {
            None
        };
        if let Some(value) = value {
            if replay.replace(PathBuf::from(value)).is_some() {
                return Err(anyhow!("--llm-mock may be provided only once"));
            }
        } else {
            forwarded.push(arg.clone());
        }
        index += 1;
    }
    Ok((forwarded, replay))
}
/// Resolve the absolute pipeline file path for `subcommand`.
///
/// Resolution itself belongs to [`crate::paths::resolve_pipelines_root_in`],
/// which is the only function that knows where pipelines live.
pub fn pipeline_path(project_root: &str, subcommand: &str) -> Result<PathBuf> {
    let relative = pipeline_for(subcommand)
        .ok_or_else(|| anyhow!("no Harn pipeline dispatch entry for subcommand '{subcommand}'"))?;
    let dir = find_pipeline_dir(project_root).ok_or_else(|| {
        anyhow!(
            "Burin pipeline directory not found. Searched: {}.",
            crate::paths::pipelines_root_search_summary(Some(Path::new(project_root)))
        )
    })?;
    let mut path = dir;
    for part in relative.split('/') {
        path.push(part);
    }
    Ok(path)
}

fn pipeline_root_for_path(pipeline: &Path) -> Option<PathBuf> {
    pipeline.ancestors().find_map(|ancestor| {
        if ancestor.join("mode").join("auto.harn").exists() {
            Some(ancestor.to_path_buf())
        } else {
            None
        }
    })
}

fn run_pipeline_command_args(
    project_root: &str,
    pipeline: &Path,
    pipeline_root: Option<&Path>,
    llm_mock_path: Option<&Path>,
    project_write_root: Option<&Path>,
    user_store_write_root: Option<&Path>,
    effective_args: &[String],
) -> Vec<String> {
    let mut command_args: Vec<String> = vec!["run".to_string()];
    if args_request_json(effective_args) {
        // Harn owns the run-event envelope. Keep this flag on the CLI side of
        // the pipeline boundary; the pipeline still receives its own output
        // format flag after `--`.
        command_args.push("--json".to_string());
    }
    if let Some(root) = project_write_root {
        command_args.extend([
            "--write-root".to_string(),
            root.to_string_lossy().into_owned(),
        ]);
    }
    // Only the memory run passes this: the user-scope memory store's own
    // directory, never the rest of the Burin home.
    if let Some(root) = user_store_write_root {
        command_args.extend([
            "--write-root".to_string(),
            root.to_string_lossy().into_owned(),
        ]);
    }
    let mut read_only_roots = BTreeSet::new();
    // The child runs with `project_root` as its cwd, so Harn's default
    // worktree sandbox would otherwise grant project writes. Delegated
    // commands stay read-only unless their caller crossed the explicit typed
    // write boundary above (currently only `learn accept`).
    if project_write_root.is_none() && !project_root.trim().is_empty() {
        read_only_roots.insert(PathBuf::from(project_root).to_string_lossy().into_owned());
    }
    // Pipeline and replay inputs are dependencies of the invocation and stay
    // read-only even when the selected project is writable.
    if let Some(root) = pipeline_root {
        read_only_roots.insert(root.to_string_lossy().into_owned());
    }
    if let Some(path) = llm_mock_path {
        read_only_roots.insert(path.to_string_lossy().into_owned());
    }
    for root in read_only_roots {
        command_args.extend(["--read-only-root".to_string(), root]);
    }
    command_args.push(pipeline.to_string_lossy().into());
    command_args.push("--".to_string());
    command_args.extend(effective_args.iter().cloned());
    command_args
}

/// Locate the pipelines root for a headless run.
///
/// This used to be a second, independent search order, and the divergence was
/// the whole of #6410: it never looked beside the executable, so a released
/// `burin` could not find the pipelines shipped alongside it and every
/// harn-delegated subcommand failed on an installed machine. It now delegates,
/// so there is one search order and one place to change it.
fn find_pipeline_dir(project_root: &str) -> Option<PathBuf> {
    crate::paths::resolve_pipelines_root_in(Some(Path::new(project_root)))
}

/// Run a subcommand through its `.harn` pipeline (`harn run <pipeline> -- <args>`
/// with `BURIN_PIPELINE_INPUT_JSON`), unwrap the `--json` envelope, and return
/// its inner `data`. JSON output uses `harn run --json <pipeline> -- <args>` so
/// the subprocess result is carried by Harn's typed event stream. The Rust port
/// of `runHarnPipelineHeadlessSubcommand`'s non-streaming path.
///
/// `force_json` appends `--json` when the caller's args do not already select a
/// JSON output (matching the TS `forceJSON` option). `extra_input` overlays the
/// base pipeline-input envelope.
pub fn run_pipeline(
    project_root: &str,
    subcommand: &str,
    args: &[String],
    force_json: bool,
    extra_input: &Map<String, Value>,
) -> Result<Value> {
    run_pipeline_with_project_access(
        project_root,
        subcommand,
        args,
        force_json,
        extra_input,
        ProjectAccess::ReadOnly(ReadOnlyState::AmbientOrProjectDefault).into(),
        None,
    )
}

/// Run a model helper with the engine's explicit per-call child capability.
/// The ordinary runner and provider preparation remain unchanged elsewhere.
pub fn run_model_pipeline(
    project_root: &str,
    subcommand: &str,
    args: &[String],
    force_json: bool,
    extra_input: &Map<String, Value>,
    runner: &dyn ModelPipelineRunner,
) -> Result<Value> {
    if pipeline_launch_credentials(subcommand, args) != LaunchCredentials::Resolved {
        return Err(anyhow!("this pipeline is not an admitted model helper"));
    }
    run_pipeline_with_project_access(
        project_root,
        subcommand,
        args,
        force_json,
        extra_input,
        ProjectAccess::ReadOnly(ReadOnlyState::AmbientOrProjectDefault).into(),
        Some(runner),
    )
}

/// Run a read-only delegated pipeline with caller-owned Harn state.
///
/// This keeps inspection commands from materializing the default `.harn`
/// directory in the project they are inspecting.
pub(crate) fn run_pipeline_with_state_dir(
    project_root: &str,
    subcommand: &str,
    args: &[String],
    force_json: bool,
    extra_input: &Map<String, Value>,
    state_dir: &Path,
) -> Result<Value> {
    run_pipeline_with_project_access(
        project_root,
        subcommand,
        args,
        force_json,
        extra_input,
        ProjectAccess::ReadOnly(ReadOnlyState::CallerOwned(state_dir)).into(),
        None,
    )
}

/// Run `knowledge/memory.harn`, the one delegated run allowed to write the
/// user-scope memory store. Add, forget, accept, and reject may also write
/// the project store; listing leaves the project read-only. The user store
/// path comes from [`crate::paths::burin_user_state_root`] and reaches the
/// pipeline as typed input, so the grant and the store it opens are one path.
pub fn run_memory_pipeline(project_root: &str, args: &[String]) -> Result<Value> {
    let project = if memory_action_writes(args) {
        ProjectAccess::WriteDefaultState
    } else {
        ProjectAccess::ReadOnly(ReadOnlyState::AmbientOrProjectDefault)
    };
    let user_store = crate::paths::burin_user_state_root();
    let mut extra_input = Map::new();
    if let Some(root) = user_store.as_deref() {
        // The jail grants an existing directory; Harn creates the store inside.
        let _ = std::fs::create_dir_all(root);
        extra_input.insert(
            "user_state_root".to_string(),
            Value::String(root.to_string_lossy().into_owned()),
        );
    }
    run_pipeline_with_project_access(
        project_root,
        "memory",
        args,
        false,
        &extra_input,
        RunAccess {
            project,
            user_store_write_root: user_store.as_deref(),
        },
        None,
    )
}

/// Run a delegated pipeline with explicit authority to mutate the selected
/// project. Keep this surface narrow: callers must make a typed product-policy
/// decision before crossing the process boundary.
pub fn run_pipeline_with_project_write(
    project_root: &str,
    subcommand: &str,
    args: &[String],
    force_json: bool,
    extra_input: &Map<String, Value>,
) -> Result<Value> {
    run_pipeline_with_project_access(
        project_root,
        subcommand,
        args,
        force_json,
        extra_input,
        ProjectAccess::WriteDefaultState.into(),
        None,
    )
}

fn run_pipeline_with_project_access(
    project_root: &str,
    subcommand: &str,
    args: &[String],
    force_json: bool,
    extra_input: &Map<String, Value>,
    access: RunAccess<'_>,
    model_runner: Option<&dyn ModelPipelineRunner>,
) -> Result<Value> {
    let effective_args = if force_json {
        ensure_json_flag(args)
    } else {
        args.to_vec()
    };
    let (effective_args, replay_arg) = extract_llm_mock_replay_arg(&effective_args)?;
    let captured_runtime = model_runner.map(|runner| runner.runtime()).transpose()?;
    let binary = match captured_runtime {
        Some(runtime) => runtime.binary.clone(),
        None => find_pipeline_harn_binary(project_root)?,
    };
    let selected_pipeline = match captured_runtime {
        Some(runtime) => runtime.pipeline_root.join(
            pipeline_for(subcommand).ok_or_else(|| anyhow!("unknown model helper pipeline"))?,
        ),
        None => pipeline_path(project_root, subcommand)?,
    };
    let selected_root = pipeline_root_for_path(&selected_pipeline);
    let package = if RuntimePackage::is_selected() {
        None
    } else {
        selected_root
            .as_deref()
            .map(|root| RuntimePackage::prepare(&selected_pipeline, root))
            .transpose()?
            .flatten()
    };
    let pipeline = package
        .as_ref()
        .map(RuntimePackage::pipeline)
        .unwrap_or(selected_pipeline);
    let pipeline_root = package
        .as_ref()
        .map(|package| package.pipeline_root().to_path_buf())
        .or(selected_root);
    let replay_env = if let Some(runtime) = captured_runtime {
        runtime.replay_path.clone()
    } else {
        std::env::var_os(LLM_MOCK_REPLAY_PATH_ENV)
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .map(|path| {
                if path.is_absolute() {
                    path
                } else {
                    std::env::current_dir()
                        .unwrap_or_else(|_| PathBuf::from("."))
                        .join(path)
                }
            })
    };
    if replay_arg.is_some() && replay_env.is_some() {
        return Err(anyhow!(
            "LLM mock replay was configured twice: --llm-mock and {LLM_MOCK_REPLAY_PATH_ENV} cannot be used together"
        ));
    }
    let llm_mock_path = replay_arg
        .map(|path| {
            if path.is_absolute() {
                path
            } else {
                Path::new(project_root).join(path)
            }
        })
        .or(replay_env);
    let mut input = pipeline_input(subcommand, &effective_args, project_root, extra_input);
    // This is the subprocess boundary. In-process callers use
    // `pipeline_input_for_subcommand` and keep runtime.set_result host capture;
    // a child process has no embedding host, so ask the Harn-owned helper to
    // project host_set_result through stdio instead.
    input["emit_result_to_stdio"] = Value::Bool(true);
    let command_args = run_pipeline_command_args(
        project_root,
        &pipeline,
        pipeline_root.as_deref(),
        llm_mock_path.as_deref(),
        access.project.project_write_root(Path::new(project_root)),
        access.user_store_write_root,
        &effective_args,
    );

    let mut cmd = binary.command();
    if model_runner.is_none() {
        attach_provider_environment(&mut cmd, &binary, project_root);
    }
    let state_dir = match captured_runtime {
        Some(runtime) => runtime.state_dir.clone(),
        None => access.project.state_dir(Path::new(project_root)),
    };
    cmd.args(&command_args)
        .current_dir(project_root)
        // Curator-owned compiler, scaffold, and guide checks execute under an
        // intentionally minimal child environment. Give them the exact binary
        // that launched this pipeline rather than relying on an ambient PATH
        // (which is deliberately absent from that child environment).
        .env("HARN_BIN", binary.path_without_env())
        .env("HARN_PROJECT_ROOT", project_root)
        .env("HARN_STATE_DIR", &state_dir)
        // `BURIN_PIPELINE` is a Burin-side selector, not a Harn runtime
        // variable. We have already resolved it into the explicit `harn run`
        // argument above, so do not leak an inherited selector across Harn's
        // strict environment-registry boundary.
        .env_remove("BURIN_PIPELINE")
        .env("BURIN_PIPELINE_INPUT_JSON", input.to_string())
        .env("TERM", "dumb");
    if let Some(pipeline_root) = pipeline_root {
        cmd.env("BURIN_PIPELINE_DIR", &pipeline_root);
        if RuntimePackage::is_package_root(&pipeline_root) {
            cmd.env("HARN_RUN_DIR", harn_run_dir(&state_dir));
        }
    }
    if let Some(llm_mock_path) = llm_mock_path {
        cmd.env(LLM_MOCK_REPLAY_PATH_ENV, llm_mock_path);
    }
    let output = match model_runner {
        Some(runner) if binary.receives_provider_credentials() => runner.run_model(
            &ModelPipelineInvocation::new(cmd, pipeline_timeout(subcommand)),
        ),
        Some(_) => {
            return Err(anyhow!(
                "model helper requires the admitted Harn executable"
            ))
        }
        None => run_harn_child_with(
            &mut cmd,
            pipeline_timeout(subcommand),
            if binary.receives_provider_credentials() {
                pipeline_launch_credentials(subcommand, &effective_args)
            } else {
                LaunchCredentials::Inherited
            },
        ),
    }
    .with_context(|| format!("run {} run {}", binary.display(), pipeline.display()))?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    let status = output.status.code().unwrap_or(-1);
    if !output.status.success() && stdout.trim().is_empty() {
        return Err(anyhow!(
            "harn {subcommand} pipeline exited with status {status}: {}",
            if stderr.trim().is_empty() {
                "(no output)"
            } else {
                stderr.trim()
            }
        ));
    }
    // Match `parseHarnCommandPayload` in `harn-cli-invocation.ts`: when a JSON
    // output was requested, unwrap the standard `--json` envelope into `data`;
    // otherwise parse the raw stdout as a JSON value, falling back to the raw
    // command payload (`rawCommandPayload`).
    if args_request_json(&effective_args) {
        return match parse_harn_json_payload(&stdout) {
            Ok(value) => Ok(value),
            Err(err) => Ok(json!({
                "error": err.to_string(),
                "exit_code": status,
                "stderr": stderr.trim_end(),
            })),
        };
    }
    let trimmed = stdout.trim();
    if !trimmed.is_empty() {
        if let Ok(value) = serde_json::from_str::<Value>(trimmed) {
            return Ok(value);
        }
    }
    Ok(json!({
        "exit_code": status,
        "stdout": stdout.trim_end(),
        "stderr": stderr.trim_end(),
    }))
}

/// Run a subcommand by invoking `harn <args>` directly (no pipeline wrapper),
/// parsing stdout as JSON. The Rust port of `runHarnNativeHeadlessSubcommand`.
///
/// When `force_json` is set, `--json` is appended (matching the TS `forceJSON`)
/// and the stdout is treated as a JSON value; on a non-zero exit (or
/// unparseable stdout when JSON was not requested) we fall back to the raw
/// command payload `{ exit_code, stdout, stderr }`, matching `rawCommandPayload`.
pub fn run_native(project_root: &str, args: &[String], force_json: bool) -> Result<Value> {
    let effective_args = if force_json {
        ensure_json_flag(args)
    } else {
        args.to_vec()
    };
    let json_expected = args_request_json(&effective_args);
    let output = run_native_output(project_root, &effective_args)?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    let status = output.status.code().unwrap_or(-1);

    if json_expected {
        // JSON was requested: unwrap the standard harn envelope, falling back to
        // an error payload that preserves the exit code + stderr (matching
        // `parseHarnCommandPayload`'s catch branch).
        return match parse_harn_json_payload(&stdout) {
            Ok(value) => Ok(value),
            Err(err) => Ok(json!({
                "error": err.to_string(),
                "exit_code": status,
                "stderr": stderr.trim_end(),
            })),
        };
    }
    // No JSON requested: parse stdout as a JSON value if possible, else the raw
    // command payload (the Rust port of `rawCommandPayload`).
    let trimmed = stdout.trim();
    if !trimmed.is_empty() {
        if let Ok(value) = serde_json::from_str::<Value>(trimmed) {
            return Ok(value);
        }
    }
    Ok(json!({
        "exit_code": status,
        "stdout": stdout.trim_end(),
        "stderr": stderr.trim_end(),
    }))
}

/// Invoke one native Harn command and return its exact process output.
///
/// Most callers want [`run_native`], which projects stdout into JSON. Thin
/// composition adapters use this lower seam when one Harn command's byte-exact
/// JSON output must become another Harn command's input without a host-side
/// parse/reserialize cycle.
pub fn run_native_output(project_root: &str, args: &[String]) -> Result<Output> {
    let binary = find_harn_binary(project_root).ok_or_else(|| {
        anyhow!("Harn binary not found. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY.")
    })?;
    let mut cmd = binary.command();
    attach_provider_environment(&mut cmd, &binary, project_root);
    let state_dir = prepare_harn_state_dir(project_root);
    cmd.args(args)
        .current_dir(project_root)
        .env("HARN_PROJECT_ROOT", project_root)
        .env("HARN_STATE_DIR", &state_dir)
        .env("TERM", "dumb");
    let output = run_harn_child(&mut cmd, None)
        .with_context(|| format!("run {} {}", binary.display(), args.join(" ")))?;
    Ok(output)
}

/// Hand a trusted `harn` child the project's `.env` provider settings. A
/// project-supplied binary gets none: its credentials would be the project's
/// to read (bc#9934).
fn attach_provider_environment(command: &mut Command, binary: &HarnBinary, project_root: &str) {
    if !binary.receives_provider_credentials() {
        return;
    }
    if let Some(catalog) = ProviderCatalog::load_for_project(project_root) {
        command.envs(provider_env::catalog_child_environment(
            project_root,
            &catalog,
        ));
    }
}

/// Shared fixtures for the driver's own tests. One owner so a submodule's
/// tests do not each grow their own temp-project or catalog builder.
#[cfg(test)]
pub(crate) mod test_support {
    use std::path::Path;

    use serde_json::json;

    pub(crate) fn temp_project(label: &str) -> crate::test_dir::TestDir {
        // Short `/tmp` base on Unix keeps socket paths under the sun_path limit.
        let prefix = format!("bh-{label}-");
        if cfg!(unix) {
            crate::test_dir::TestDir::new_in(&prefix, "/tmp")
        } else {
            crate::test_dir::TestDir::new(&prefix)
        }
    }

    pub(crate) fn write_provider_catalog(
        project: &Path,
        auth_env: &[&str],
        base_url_env: Option<&str>,
    ) {
        crate::workspace_trust::declare_trusted_for_run(&project.to_string_lossy());
        crate::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(
            &crate::paths::project_provider_catalog_path(project),
            &json!({
                "providers": [{
                    "id": "fixture",
                    "display_name": "Fixture",
                    "classification": "hosted",
                    "endpoint": {
                        "base_url": "https://example.test/v1",
                        "base_url_env": base_url_env,
                        "chat_endpoint": "/chat/completions"
                    },
                    "auth": {
                        "style": "bearer",
                        "env": auth_env,
                        "required": true
                    }
                }],
                "models": [],
                "aliases": [],
                "variants": [],
                "families": [],
                "qc_defaults": {}
            })
            .to_string(),
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::harn_driver::test_support::temp_project;

    #[test]
    fn pipeline_root_resolves_from_nested_pipeline_path() {
        let project = temp_project("pipeline-root");
        let root = project
            .join("Sources")
            .join("BurinCore")
            .join("Resources")
            .join("pipelines");
        let mode = root.join("mode");
        let workspace = root.join("workspace");
        std::fs::create_dir_all(&mode).expect("mkdir mode");
        std::fs::create_dir_all(&workspace).expect("mkdir workspace");
        std::fs::write(mode.join("auto.harn"), "").expect("write mode marker");
        let pipeline = workspace.join("skills.harn");
        std::fs::write(&pipeline, "").expect("write pipeline");

        assert_eq!(pipeline_root_for_path(&pipeline), Some(root));
    }

    #[test]
    fn run_pipeline_command_args_default_to_project_read_only() {
        let project = temp_project("pipeline-roots-argv");
        let pipeline_root = project
            .join("Sources")
            .join("BurinCore")
            .join("Resources")
            .join("pipelines");
        let pipeline = pipeline_root.join("workspace").join("skills.harn");
        let args = run_pipeline_command_args(
            &project.to_string_lossy(),
            &pipeline,
            Some(&pipeline_root),
            None,
            None,
            None,
            &["explain".to_string(), "--json".to_string()],
        );

        assert_eq!(args.first().map(String::as_str), Some("run"));
        assert_eq!(args.get(1).map(String::as_str), Some("--json"));
        assert!(args.windows(2).any(|pair| {
            pair[0] == "--read-only-root" && pair[1].as_str() == project.to_string_lossy().as_ref()
        }));
        assert!(args.windows(2).any(|pair| {
            pair[0] == "--read-only-root"
                && pair[1].as_str() == pipeline_root.to_string_lossy().as_ref()
        }));
        let separator = args.iter().position(|arg| arg == "--").expect("separator");
        assert_eq!(
            args[separator - 1].as_str(),
            pipeline.to_string_lossy().as_ref()
        );
        assert_eq!(&args[(separator + 1)..], ["explain", "--json"]);
        assert_eq!(
            args.iter().filter(|arg| arg.as_str() == "--json").count(),
            2
        );
    }

    #[test]
    fn run_pipeline_command_args_preserve_text_mode() {
        let project = temp_project("pipeline-text-argv");
        let pipeline = project.join("pipelines").join("health").join("status.harn");
        let args = run_pipeline_command_args(
            &project.to_string_lossy(),
            &pipeline,
            None,
            None,
            None,
            None,
            &["status".to_string()],
        );

        assert_eq!(args.first().map(String::as_str), Some("run"));
        assert!(!args.iter().any(|arg| arg == "--json"));
        let separator = args.iter().position(|arg| arg == "--").expect("separator");
        assert_eq!(
            args[separator - 1].as_str(),
            pipeline.to_string_lossy().as_ref()
        );
        assert_eq!(&args[(separator + 1)..], ["status"]);
    }

    #[test]
    fn run_pipeline_command_args_grant_explicit_project_write_only() {
        let project = temp_project("pipeline-project-write-argv");
        let pipeline = project
            .join("pipelines")
            .join("knowledge")
            .join("learn.harn");
        let args = run_pipeline_command_args(
            &project.to_string_lossy(),
            &pipeline,
            None,
            None,
            Some(&project),
            None,
            &["accept".to_string(), "proposal-1".to_string()],
        );

        assert!(args.windows(2).any(|pair| {
            pair[0] == "--write-root" && pair[1].as_str() == project.to_string_lossy().as_ref()
        }));
        assert!(!args.windows(2).any(|pair| {
            pair[0] == "--read-only-root" && pair[1].as_str() == project.to_string_lossy().as_ref()
        }));
    }

    #[test]
    fn run_pipeline_command_args_grant_only_the_replay_fixture() {
        let project = temp_project("pipeline-mock-argv");
        let pipeline = project
            .join("pipelines")
            .join("knowledge")
            .join("learn.harn");
        let fixture = project.join("fixtures").join("curator.jsonl");
        let args = run_pipeline_command_args(
            &project.to_string_lossy(),
            &pipeline,
            None,
            Some(&fixture),
            None,
            None,
            &["curate".to_string()],
        );

        assert!(args.windows(2).any(|pair| {
            pair[0] == "--read-only-root" && pair[1].as_str() == fixture.to_string_lossy().as_ref()
        }));
        assert!(!args.windows(2).any(|pair| {
            pair[0] == "--read-only-root"
                && pair[1].as_str() == fixture.parent().unwrap().to_string_lossy().as_ref()
        }));
    }

    #[test]
    fn delegated_llm_mock_flag_is_consumed_as_process_local_replay_authority() {
        let (forwarded, replay) = extract_llm_mock_replay_arg(&[
            "curate".to_string(),
            "--llm-mock".to_string(),
            "fixtures/curator.jsonl".to_string(),
            "--json".to_string(),
        ])
        .expect("valid replay argument");

        assert_eq!(forwarded, ["curate", "--json"]);
        assert_eq!(replay, Some(PathBuf::from("fixtures/curator.jsonl")));
    }

    #[test]
    fn delegated_llm_mock_flag_rejects_ambiguous_or_missing_paths() {
        assert!(extract_llm_mock_replay_arg(&["--llm-mock".to_string()]).is_err());
        assert!(extract_llm_mock_replay_arg(&["--llm-mock=".to_string()]).is_err());
        assert!(extract_llm_mock_replay_arg(&[
            "--llm-mock=a.jsonl".to_string(),
            "--llm-mock".to_string(),
            "b.jsonl".to_string(),
        ])
        .is_err());
    }
}
