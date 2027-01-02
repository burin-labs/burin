//! Agent Studio runs: record a branchable run tape of one agent task, or
//! rerun a recorded task from the first model call a prompt edit changes.
//!
//! Harn owns the tape, the verified prefix and the prompt-edit admission
//! (`harn_vm::run_tape`). This module is the host half the Harn contract asks
//! for: it captures the workspace before the run, gives each branch a private
//! working copy, and carries the branch scope onto the engine thread
//! that runs the VM.
//!
//! A Studio run directory holds `run.tape` (and its `run.tape.cas/`),
//! `studio-run.json`, which names the task, model, run flags and workspace seed, and
//! `studio-result.json`, written when the run closes with the result of the run's
//! check command, its wall time and cost. Seeds live in `studio/seeds/` in
//! Burin's home (`~/.burin`, or `BURIN_HOME`), outside every project. The caller names the run
//! directory; the Mac app keeps its own in `~/.burin/studio/runs/`. A branch
//! writes its own directory of the same shape with its own retained seed, so it
//! can be branched again.

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Instant;

use anyhow::{anyhow, bail, Context, Result};
use burin_tui_durable_file::{restrict_directory_to_owner, restrict_file_to_owner};
use burin_tui_util::workspace_trust::declare_trusted_for_run;
use harn_hostlib::workspace_checkpoint::{
    tape_effect_observer, ReplayWorkspace, SavedReplayWorkspace, SeedLimits,
};
use harn_vm::run_tape::{
    plan_prompt_branch, start_branch_with_sources, start_recording, BranchDivergence, BranchGuard,
    BranchPlan, BranchReport, BranchScope, PromptSourceEdit, RecordingLevel, ReplaySourceRoot,
    RunTapeGuard, TapeWorkspace, TAPE_FILE_NAME,
};
use harn_vm::testbench::tape::{EventTape, TAPE_FORMAT_VERSION};
use serde::{Deserialize, Serialize};

/// `studio-run.json` inside a Studio run directory.
pub const RUN_FILE_NAME: &str = "studio-run.json";
const RUN_SCHEMA: &str = "burin.studio_run.v1";
/// `studio-result.json`: how the run ended, written when the run closes.
pub const RESULT_FILE_NAME: &str = "studio-result.json";

/// What a Studio run directory records about its run.
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct StudioRunFile {
    pub schema: String,
    pub task: String,
    pub model: Option<String>,
    pub mode: String,
    /// Every other input that shapes the run, so a branch reruns the same run
    /// without the caller repeating its flags.
    pub flags: RunFlags,
    /// The seed the run started from; each branch forks an independent copy.
    pub workspace: SavedReplayWorkspace,
    /// The run this one branched from, when it is a branch.
    pub branched_from: Option<PathBuf>,
    /// The pipelines root the run executed. An installed app stages its
    /// pipelines at one path per build, and the tape names prompt templates by
    /// that path, so a branch from another build re-roots edits from here.
    pub pipeline_root: PathBuf,
}

/// The headless agent flags that reach the run's pipeline input. A branch that
/// changed one would diverge at its first model call, so it inherits them.
///
/// An unknown field is skipped: a recording may name a flag that is gone since.
#[derive(Clone, Debug, Default, PartialEq, Deserialize, Serialize)]
pub struct RunFlags {
    pub verify_command: Option<String>,
    #[serde(default)]
    pub required_checks: Vec<String>,
    pub needs_link: Option<bool>,
    pub goal: Option<String>,
    pub goal_acceptance: Option<String>,
    pub approve: Option<String>,
    pub sandbox_profile: Option<String>,
    pub read_roots: Vec<String>,
    pub command_policy: Option<String>,
    pub no_web: bool,
    pub thinking: bool,
    pub effort: Option<String>,
}

impl StudioRunFile {
    pub fn load(dir: &Path) -> Result<Self> {
        let path = dir.join(RUN_FILE_NAME);
        let run: Self = serde_json::from_slice(
            &std::fs::read(&path).with_context(|| format!("read {}", path.display()))?,
        )
        .with_context(|| format!("parse {}", path.display()))?;
        if run.schema != RUN_SCHEMA {
            bail!(
                "{} is {}, expected {RUN_SCHEMA}",
                path.display(),
                run.schema
            );
        }
        Ok(run)
    }
}

const RECORDING_STARTED_NOTICE: &str = "Recording this run. The recording keeps your prompts, \
     the model's replies and every file the agent reads, including any passwords or keys in them.";

pub const OLDER_RECORDING: &str =
    "This recording is from an older version; record it again to replay it.";

const TRUST_TAKEN_AWAY: &str = "This project was trusted when the run was recorded and isn't now, \
     so the replay couldn't follow the recording. Trust the project and replay it again.";

/// Burin has no share command, so this is said where a person gets the path.
fn recording_saved_notice(dir: &Path) -> String {
    format!(
        "The recording is in {}. It isn't redacted, so check it before you share it.",
        dir.display()
    )
}

/// What the caller asked for.
#[derive(Clone, Debug, Default)]
pub struct StudioRequest {
    /// Write this run's tape and run file here.
    pub record: Option<PathBuf>,
    /// Rerun the task recorded in this Studio run directory.
    pub branch_from: Option<PathBuf>,
    /// Source-checked prompt edits (a JSON array of Harn `PromptSourceEdit`).
    pub prompt_edits: Option<PathBuf>,
    /// Serve exactly this many recorded model calls instead of planning from edits.
    pub live_after: Option<u64>,
}

impl StudioRequest {
    pub fn is_empty(&self) -> bool {
        self.record.is_none() && self.branch_from.is_none()
    }
}

/// A Studio run in progress. Keep it alive until the engine has shut down:
/// it owns the workspace lease, the recorder and the branch.
pub struct StudioRun {
    workspace: ReplayWorkspace,
    /// The project the copy came from, with the trust it had when this run
    /// started. `None` when Burin didn't make the recorded copy itself.
    origin: Option<SeedOrigin>,
    /// The recorded run's project was trusted then and isn't now.
    trust_taken_away: bool,
    record_dir: Option<PathBuf>,
    recording: Option<RunTapeGuard>,
    branch: Option<BranchGuard>,
    /// The branch's private state, removed with the run.
    branch_state: Option<tempfile::TempDir>,
    planned: Option<StudioBranchPoint>,
    /// The task and model recorded by the baseline, for a branch that names neither.
    baseline: Option<StudioRunFile>,
    /// The run's check command, inherited by a branch from its recording.
    check: Option<String>,
    /// The check run on the untouched seed before a recording starts. A check
    /// that already passes there can't show the task was done.
    check_before: Option<check::CheckResult>,
    check_blocked_reason: Option<String>,
    /// Why the replay stopped or could not run its commands, in the product's words.
    replay_refusal: Option<serde_json::Value>,
    started: Instant,
    result: Option<serde_json::Value>,
}

#[derive(Clone, Debug, Serialize)]
pub struct StudioBranchPoint {
    pub live_after_calls: u64,
    pub first_live_call: u64,
    pub planned_from_edits: bool,
}

struct BranchInputs {
    tape: EventTape,
    edits: Vec<PromptSourceEdit>,
    point: StudioBranchPoint,
}

/// Read the recorded branch point without restoring a workspace, starting an
/// execution, or calling a provider. Admission uses these same inputs.
pub fn plan_branch(request: &StudioRequest) -> Result<StudioBranchPoint> {
    Ok(branch_inputs(request)?.point)
}

fn branch_inputs(request: &StudioRequest) -> Result<BranchInputs> {
    let from = request
        .branch_from
        .as_deref()
        .ok_or_else(|| anyhow!("branch planning needs --branch-from"))?;
    let tape_path = from.join(TAPE_FILE_NAME);
    let tape = EventTape::load(&tape_path)
        .map_err(|error| anyhow!("load {}: {error}", tape_path.display()))?;
    // Harn branches only its current format; refuse before anything is restored.
    if tape.header.version < TAPE_FORMAT_VERSION {
        bail!(OLDER_RECORDING);
    }
    let edits: Vec<PromptSourceEdit> = match request.prompt_edits.as_deref() {
        Some(path) => serde_json::from_slice(
            &std::fs::read(path).with_context(|| format!("read {}", path.display()))?,
        )
        .with_context(|| format!("parse prompt edits {}", path.display()))?,
        None => Vec::new(),
    };
    let point = match (request.live_after, edits.is_empty()) {
        (Some(live_after_calls), _) => StudioBranchPoint {
            live_after_calls,
            first_live_call: live_after_calls
                .checked_add(1)
                .ok_or_else(|| anyhow!("--live-after {live_after_calls} is out of range"))?,
            planned_from_edits: false,
        },
        (None, false) => {
            let point = plan_prompt_branch(&tape, &edits).map_err(|error| anyhow!(error))?;
            StudioBranchPoint {
                live_after_calls: point.live_after_calls,
                first_live_call: point.first_live_call,
                planned_from_edits: true,
            }
        }
        (None, true) => bail!("--branch-from needs --prompt-edits or --live-after"),
    };
    Ok(BranchInputs { tape, edits, point })
}

/// The branch the engine thread enters around the VM. One per process,
/// because Harn's run tape is process-scoped too.
static ARMED_BRANCH: Mutex<Option<BranchScope>> = Mutex::new(None);

/// The user-level state the agent writes during a run (learned context). The
/// recording declares it so a branch replays those writes into its own state
/// root instead of refusing them.
fn user_state_roots() -> Result<Vec<PathBuf>> {
    let root = burin_tui_util::paths::burin_user_state_root()
        .ok_or_else(|| anyhow!("no home directory for Burin's user state"))?;
    std::fs::create_dir_all(&root).with_context(|| format!("create {}", root.display()))?;
    Ok(vec![root])
}

/// Private storage for workspace seeds, outside every project.
fn seed_storage_path() -> Result<PathBuf> {
    let home = burin_tui_util::paths::burin_home()
        .ok_or_else(|| anyhow!("no home directory to keep the workspace seed in"))?;
    Ok(home.join("studio").join("seeds"))
}

/// The retained Studio recordings that can still refer to staged runtime packages.
pub fn runtime_package_references() -> burin_tui_util::runtime_package::RecordingReferences {
    use burin_tui_util::runtime_package::RecordingReferences;
    match seed_storage_path().and_then(|path| seed_store::recorded_pipeline_roots(&path)) {
        Ok(roots) => RecordingReferences::Complete(roots),
        Err(error) => RecordingReferences::Unmeasured(error.to_string()),
    }
}

fn seed_storage() -> Result<PathBuf> {
    let dir = seed_storage_path()?;
    std::fs::create_dir_all(&dir).with_context(|| format!("create {}", dir.display()))?;
    #[cfg(unix)]
    std::fs::set_permissions(
        &dir,
        <std::fs::Permissions as std::os::unix::fs::PermissionsExt>::from_mode(0o700),
    )
    .with_context(|| format!("restrict {}", dir.display()))?;
    // Harn records seeds by their resolved path; keep the store's the same.
    let dir = dir
        .canonicalize()
        .with_context(|| format!("resolve {}", dir.display()))?;
    if let Some(notice) = seed_store::prune(&dir, std::time::SystemTime::now()).notice() {
        eprintln!("{notice}");
    }
    Ok(dir)
}

/// Remove every copy of a project that no run uses any more. The Mac app asks
/// for this after it deletes a run.
pub fn remove_unused_copies() -> Result<()> {
    seed_storage().map(drop)
}

fn claim_record_directory(dir: &Path) -> Result<()> {
    if let Some(parent) = dir.parent().filter(|path| !path.as_os_str().is_empty()) {
        std::fs::create_dir_all(parent)
            .with_context(|| format!("create parent of {}", dir.display()))?;
    }
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(dir).with_context(|| {
        format!(
            "create new Studio run directory {} (it must not already exist)",
            dir.display()
        )
    })
}

/// Make every file of a closed recording readable only by its owner. Until
/// then the run directory's own mode keeps others out.
fn restrict_recording(dir: &Path) {
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        match entry.file_type() {
            Ok(kind) if kind.is_dir() => {
                restrict_directory_to_owner(&entry.path());
                restrict_recording(&entry.path());
            }
            Ok(kind) if kind.is_file() => restrict_file_to_owner(&entry.path()),
            _ => {}
        }
    }
}

/// The armed branch scope, if any, for the engine thread to enter.
pub(crate) fn armed_branch() -> Option<BranchScope> {
    ARMED_BRANCH.lock().ok().and_then(|slot| slot.clone())
}

impl StudioRun {
    /// Prepare the workspace and arm recording and branching. Returns the
    /// directory the agent must run in: the restored or captured working copy,
    /// never the caller's own tree.
    pub fn start(
        request: &StudioRequest,
        project_root: &Path,
        task: Option<&str>,
        model: Option<&str>,
        mode: &str,
        flags: &RunFlags,
    ) -> Result<Self> {
        // Read the branch first, so a recording that can't branch is refused
        // before a run directory or a working copy exists.
        let branch = request
            .branch_from
            .is_some()
            .then(|| branch_inputs(request))
            .transpose()?;
        let claimed_branch_directory = match (&request.branch_from, &request.record) {
            (Some(_), Some(dir)) => {
                claim_record_directory(dir)?;
                true
            }
            _ => false,
        };
        // A Studio run measures its prompts, so it never answers from the
        // project's response cache. The cache's directory write would also be
        // an unrecorded file effect in a branch prefix. Set before the engine
        // starts any thread.
        std::env::set_var("BURIN_CACHE_DISABLE", "1");
        let baseline = request
            .branch_from
            .as_deref()
            .map(StudioRunFile::load)
            .transpose()?;
        // Trust is asked anew for every run. A replay asks about the project
        // its copy came from, which the seed store knows. The recording itself
        // can't say, because anyone can write one.
        let seeds = seed_storage()?;
        let recorded_origin = baseline
            .as_ref()
            .and_then(|run| seed_store::origin(&seeds, run.workspace.storage_path()));
        let origin = match (&baseline, &recorded_origin) {
            (Some(_), recorded) => recorded.as_ref().map(|from| SeedOrigin::now(&from.project)),
            (None, _) => Some(SeedOrigin::now(project_root)),
        };
        let trusted = origin.as_ref().is_some_and(|from| from.trusted);
        let trust_taken_away = !trusted && recorded_origin.is_some_and(|from| from.trusted);
        let mut workspace = match (&baseline, &request.record) {
            (Some(baseline), _) => ReplayWorkspace::fork_saved_in(&baseline.workspace, &seeds)
                .map_err(|error| anyhow!("fork the recorded workspace: {error}"))?,
            (None, Some(_)) => {
                // The seed carries the project's shared Burin context, which
                // the agent reads, but not this machine's index, caches and
                // transcripts: they can be most of the tree and a run never
                // needs them restored.
                let local_state = burin_tui_util::burin_dir::local_state_paths(project_root)
                    .context("list the project's local Burin state")?;
                ReplayWorkspace::capture_excluding(
                    project_root,
                    &seeds,
                    SeedLimits::default(),
                    &local_state,
                )
                .map_err(|error| anyhow!("capture the workspace: {error}"))?
            }
            (None, None) => bail!("a Studio run needs --record-tape or --branch-from"),
        };
        if !claimed_branch_directory {
            if let Some(dir) = request.record.as_deref() {
                claim_record_directory(dir)?;
            }
        }
        // Before the run's environment is made. Git limits set for an untrusted
        // copy would be lifted command by command while recording and could
        // not be in a replay, whose commands would then differ.
        if trusted {
            declare_trusted_for_run(&workspace.path().to_string_lossy());
        }
        let check = flags
            .verify_command
            .clone()
            .filter(|command| !command.trim().is_empty());
        // A recording checks its seed first, then restores it so the agent
        // starts from the untouched copy, not the check's build output.
        let check_before = match (&baseline, &check) {
            (None, Some(command)) => {
                let before = check::run_check(command, workspace.path(), None);
                workspace
                    .restore()
                    .map_err(|error| anyhow!("restore the workspace after its check: {error}"))?;
                Some(before)
            }
            _ => None,
        };
        let mut run = Self {
            workspace,
            origin,
            trust_taken_away,
            record_dir: None,
            recording: None,
            branch: None,
            branch_state: None,
            planned: None,
            baseline,
            check,
            check_before,
            check_blocked_reason: None,
            replay_refusal: None,
            started: Instant::now(),
            result: None,
        };
        if let Some(inputs) = branch {
            run.arm_branch(inputs)?;
        }
        if let Some(dir) = request.record.as_deref() {
            run.arm_recording(
                dir,
                task,
                model,
                mode,
                flags,
                request.branch_from.as_deref(),
            )?;
        }
        Ok(run)
    }

    /// The task the baseline recorded, for a branch that names none.
    pub fn baseline_task(&self) -> Option<&str> {
        self.baseline.as_ref().map(|run| run.task.as_str())
    }

    pub fn baseline_model(&self) -> Option<&str> {
        self.baseline.as_ref().and_then(|run| run.model.as_deref())
    }

    /// Whether the project behind this run's copy is trusted, as asked at its
    /// start. The copy has the same trust, for this run only.
    pub fn is_trusted(&self) -> bool {
        self.origin.as_ref().is_some_and(|from| from.trusted)
    }

    /// Where the agent runs.
    pub fn workspace_root(&self) -> &Path {
        self.workspace.path()
    }

    /// Block grading before the native driver can start session-owned commands.
    pub fn await_session_close(&mut self) {
        self.check_blocked_reason =
            Some("The agent session has not confirmed closing.".to_string());
    }

    /// Only a confirmed close permits grading a workspace the agent ran in.
    pub fn record_session_close(&mut self, outcome: Option<&crate::SessionCloseOutcome>) {
        self.check_blocked_reason = match outcome {
            Some(crate::SessionCloseOutcome::Closed) => None,
            Some(crate::SessionCloseOutcome::Failed { reason }) => Some(reason.clone()),
            Some(crate::SessionCloseOutcome::Skipped) | None => {
                Some("The agent session has not confirmed closing.".to_string())
            }
        };
    }

    fn arm_branch(&mut self, inputs: BranchInputs) -> Result<()> {
        let BranchInputs {
            tape,
            edits,
            point: planned,
        } = inputs;
        let baseline_root = self
            .baseline
            .as_ref()
            .map(|run| run.pipeline_root.clone())
            .ok_or_else(|| anyhow!("a branch needs its baseline run file"))?;
        let pipeline_root = current_pipeline_root()?;
        let state_root = tempfile::Builder::new()
            .prefix("burin-studio-branch-")
            .tempdir()
            .context("create the branch state directory")?;
        let guard = start_branch_with_sources(
            BranchPlan {
                tape,
                live_after_calls: planned.live_after_calls,
                workspace: self.workspace.location(),
                state_root: state_root.path().to_path_buf(),
                host_state_roots: user_state_roots()?,
                prompt_edits: edits,
            },
            pipeline_sources(baseline_root, pipeline_root),
        )
        .map_err(|error| anyhow!("start the branch: {error}"))?;
        *ARMED_BRANCH
            .lock()
            .map_err(|_| anyhow!("branch slot poisoned"))? = Some(guard.scope());
        self.branch = Some(guard);
        self.branch_state = Some(state_root);
        self.planned = Some(planned);
        Ok(())
    }

    fn arm_recording(
        &mut self,
        dir: &Path,
        task: Option<&str>,
        model: Option<&str>,
        mode: &str,
        flags: &RunFlags,
        branched_from: Option<&Path>,
    ) -> Result<()> {
        let workspace = self.workspace.persist();
        let file = StudioRunFile {
            schema: RUN_SCHEMA.to_string(),
            task: task
                .or(self.baseline_task())
                .ok_or_else(|| anyhow!("a Studio run needs a task"))?
                .to_string(),
            model: model.or(self.baseline_model()).map(str::to_string),
            mode: mode.to_string(),
            flags: flags.clone(),
            workspace,
            branched_from: branched_from.map(Path::to_path_buf),
            pipeline_root: current_pipeline_root()?,
        };
        std::fs::write(dir.join(RUN_FILE_NAME), serde_json::to_vec_pretty(&file)?)
            .context("write the Studio run file")?;
        seed_store::record_owner(file.workspace.storage_path(), dir)
            .context("record the run as its seed's owner")?;
        if let Some(origin) = &self.origin {
            seed_store::record_origin(file.workspace.storage_path(), origin)
                .context("record the project its seed came from")?;
        }
        let _branch_scope = self.branch.as_ref().map(|branch| branch.scope().enter());
        self.recording = Some(
            start_recording(
                dir,
                RecordingLevel::Full,
                Some(TapeWorkspace {
                    root: self.workspace.path().to_path_buf(),
                    observer: tape_effect_observer(),
                    state_roots: user_state_roots()?,
                }),
            )
            .map_err(|error| anyhow!("start recording: {error}"))?
            .ok_or_else(|| anyhow!("full recording did not start"))?,
        );
        self.record_dir = Some(dir.to_path_buf());
        eprintln!("{RECORDING_STARTED_NOTICE}");
        Ok(())
    }

    /// Read the run's tool results for Harn refusing a replay's live commands.
    /// Call before [`StudioRun::finish`].
    pub fn note_tool_events(&mut self, tool_call_events: &serde_json::Value) {
        if self.replay_refusal.is_none() {
            self.replay_refusal = replay_refusal(tool_call_events);
        }
    }

    /// Close the recording and branch, run the check in the workspace, and report how the
    /// run went, after the engine has shut down. `cost_usd` is the run's priced
    /// total, when it has one. Later calls return the same report.
    pub fn finish(&mut self, cost_usd: Option<f64>) -> serde_json::Value {
        if let Some(result) = &self.result {
            return result.clone();
        }
        let wall_ms = u64::try_from(self.started.elapsed().as_millis()).unwrap_or(u64::MAX);
        let recording_error = self.recording.take().and_then(|guard| guard.error());
        if self.branch.is_some() {
            // A verifier and inspection run after this process exits.
            self.workspace.persist();
        }
        if let Ok(mut slot) = ARMED_BRANCH.lock() {
            *slot = None;
        }
        let branch: Option<BranchReport> = self.branch.take().map(|guard| guard.finish());
        if self.trust_taken_away && self.replay_refusal.is_none() {
            let divergence = branch.as_ref().and_then(|b| b.divergence.as_ref());
            self.replay_refusal = divergence.map(trust_taken_away);
        }
        // A branch that stopped matching its recording ran nothing of its own,
        // so its workspace says nothing about the edit.
        let (check, unchecked) = match (
            &self.check,
            &self.check_blocked_reason,
            branch.as_ref().and_then(|b| b.divergence.as_ref()),
        ) {
            (None, _, _) => (None, Some("no_check")),
            (Some(_), Some(reason), _) => {
                eprintln!("Studio did not run its check: {reason}");
                (None, Some("session_not_closed"))
            }
            (Some(_), None, Some(_)) => (None, Some("diverged")),
            (Some(command), None, None) => (
                Some(check::run_check(
                    command,
                    self.workspace.path(),
                    self.record_dir.as_deref(),
                )),
                None,
            ),
        };
        let result = serde_json::json!({
            "schema": "burin.studio_result.v1",
            "workspace": self.workspace.path(),
            "tape": self.record_dir.as_ref().map(|dir| dir.join(TAPE_FILE_NAME)),
            "recording_error": recording_error,
            "planned": self.planned,
            "branch": branch,
            "check": check,
            "check_before": self.check_before,
            "check_blocked_reason": self.check_blocked_reason,
            "unchecked": unchecked,
            "replay_refusal": self.replay_refusal,
            "wall_ms": wall_ms,
            "cost_usd": cost_usd,
        });
        if let Some(dir) = &self.record_dir {
            let _ = std::fs::write(
                dir.join(RESULT_FILE_NAME),
                serde_json::to_vec_pretty(&result).unwrap_or_default(),
            );
            restrict_recording(dir);
            eprintln!("{}", recording_saved_notice(dir));
        }
        if let Some(message) = self
            .replay_refusal
            .as_ref()
            .and_then(|refusal| refusal["message"].as_str())
        {
            eprintln!("{message}");
        }
        self.branch_state = None;
        self.result = Some(result.clone());
        result
    }
}

/// A run that ends on an error path still says why in `studio-result.json`.
impl Drop for StudioRun {
    fn drop(&mut self) {
        self.finish(None);
    }
}

mod check;
pub mod seed_store;
pub use check::CHECK_LOG_FILE_NAME;
use seed_store::SeedOrigin;

/// Harn's refusal of a live command in a replay whose workspace or pipeline
/// sources moved, on a host that cannot confine the command to the replay's
/// copy. Harn reports it only as tool-error text; burin-labs/harn#11207 asks for
/// a typed reason code to replace this match.
const HARN_RELOCATED_COMMAND_REFUSAL: &str = "live commands in a relocated replay workspace";

#[cfg(target_os = "macos")]
const REPLAY_COMMANDS_REFUSED: &str = "Replay can't run commands for this recording on this Mac. \
     Re-record the task with this version of Burin.";
#[cfg(not(target_os = "macos"))]
const REPLAY_COMMANDS_REFUSED: &str = "Replay can't run commands for this recording on this \
     computer. Re-record the task with this version of Burin.";

/// The product's words for a refused replay command, with Harn's text kept as
/// the diagnostic.
fn replay_refusal(tool_call_events: &serde_json::Value) -> Option<serde_json::Value> {
    fn find(value: &serde_json::Value) -> Option<&str> {
        match value {
            serde_json::Value::String(text) => text
                .contains(HARN_RELOCATED_COMMAND_REFUSAL)
                .then_some(text.as_str()),
            serde_json::Value::Array(items) => items.iter().find_map(find),
            serde_json::Value::Object(fields) => fields.values().find_map(find),
            _ => None,
        }
    }
    find(tool_call_events).map(|diagnostic| {
        serde_json::json!({ "message": REPLAY_COMMANDS_REFUSED, "diagnostic": diagnostic })
    })
}

/// Why a replay stopped matching, when its project lost its trust since.
fn trust_taken_away(divergence: &BranchDivergence) -> serde_json::Value {
    serde_json::json!({ "message": TRUST_TAKEN_AWAY, "diagnostic": divergence.detail })
}

/// The pipelines root this process executes, as the tape spells template paths.
fn current_pipeline_root() -> Result<PathBuf> {
    let root = burin_tui_util::paths::resolve_pipelines_root()
        .ok_or_else(|| anyhow!("find the agent pipelines this run executes"))?;
    root.canonicalize()
        .with_context(|| format!("resolve the pipelines root {}", root.display()))
}

/// The recorded pipelines root and this process's, when they differ, so Harn
/// keeps the recorded template identities that edits name while it reads the
/// templates this process staged.
fn pipeline_sources(recorded: PathBuf, current: PathBuf) -> Vec<ReplaySourceRoot> {
    if recorded == current {
        return Vec::new();
    }
    vec![ReplaySourceRoot {
        recorded,
        restored: current,
    }]
}

#[cfg(test)]
mod tests;
