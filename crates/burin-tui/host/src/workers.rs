//! `workers.*`: a pool of full Burin agents, each in its own git worktree.
//!
//! A worker is one `burin headless agent --control-socket` process rooted in a
//! fresh worktree created from the commit the project has checked out, the
//! same branch `merge` lands its work on, so merged work is the base. That
//! is the only shape in which every Burin tool, `run` included, works against
//! the worker's own checkout: the project root is bound per session, so a
//! different root is a different process.
//!
//! | Op | Effect |
//! | --- | --- |
//! | `start` | create the worktree, launch the run, reserve its spend cap |
//! | `list` / `status` | each worker's live control status, or its typed result once finished |
//! | `steer` | redirect a running worker's turn |
//! | `answer` | allow or refuse an approval the worker forwarded |
//! | `stop` | stop one worker, or with no id stop the whole pool |
//!
//! # Spend
//!
//! The pool ceiling is the parent run's own spend ceiling, and it bounds the
//! coordinator and every worker together. Each start reserves its cap against
//! that ceiling, less what the coordinator itself has spent so far, and is
//! clamped to what remains. The ceiling splits into five shares: a start that
//! names no cap reserves one, and no reservation takes the coordinator's last
//! share above what it has spent. A start that finds less than a share left
//! while workers run makes room instead of waiting: the running workers'
//! unspent budgets and what is left are re-divided equally with the newcomer,
//! each running worker's live Harn ceiling lowered over its control socket
//! before the newcomer takes the difference, so every planned worker starts
//! at once and the caps still never sum past the ceiling. A finished worker's
//! unspent budget goes back first to the running workers that made room, up
//! to their original caps. A worker that reaches a cap lowered this way ends
//! `blocked` with `pool_budget_exhausted`. A start that would leave the
//! newcomer less than a quarter share is refused as `pool_budget_exhausted`,
//! and the refusal is listed under its goal.
//!
//! A reservation is spend in flight, so it debits the coordinator too:
//! [`WorkerPool::coordinator_ceiling_usd`] is the ceiling less every
//! reservation, and the run's driver re-arms the coordinator's live Harn
//! ceiling to it before it answers the host call that moved it. A finished
//! worker's reservation shrinks to what it spent, which returns the rest to
//! the coordinator; a worker whose spend is unknown keeps its whole
//! reservation, because an unknown spend is not a zero one. The pool lives
//! and dies with its run, so a stopped run leaves no reservation behind, and
//! a pool-wide stop or the pool's drop records every worker it stopped as a
//! `stopped` result before the run ends.
//!
//! A pool with no ceiling refuses to start workers rather than run them
//! unbounded.
//!
//! # Stop
//!
//! Stopping the pool closes it to new starts first, then sends each running
//! worker the same `session/cancel` its own socket accepts from any
//! controller. A worker that cannot take a cancel yet (no session) is killed.
//! Dropping the pool stops it, so no worker outlives the responder that could
//! answer its asks.
//!
//! # Results
//!
//! A finished worker's result is classified by [`outcome::classify`] from its
//! own `--print-json` envelope. `done` needs check evidence; see that module.

use std::collections::BTreeMap;
use std::fmt;
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use burin_tui_permissions::permission_policy::TrustLevel;
use burin_tui_protocol::{
    method, prompt_delivery_receipt, session_cancel_params, session_prompt_delivery_params,
    PromptDelivery,
};
use serde_json::{json, Value};

use crate::control_client;

mod budget;
mod landing;
mod outcome;

use outcome::{DiffStat, WorkerResult};

/// How long one control-socket exchange with a worker may take.
const CONTROL_TIMEOUT: Duration = Duration::from_secs(10);
/// How often a worker's watcher checks whether its process exited.
const REAP_INTERVAL: Duration = Duration::from_millis(200);
/// The pool's ceiling splits into this many equal shares: one for each of
/// this many uncapped workers and one more kept as the coordinator's headroom.
/// A worker started without its own spend cap reserves one share.
const DEFAULT_WORKER_SHARES: f64 = 4.0;
/// Policy: the smallest budget a worker with a cap of its own starts on; a
/// worker started without one needs a full share. A worker's first turn sends
/// the task, project guidance and tool surface, about 15k input tokens, which
/// at a mid-tier model's $3 per million is $0.045. A reservation below that
/// cannot carry the worker through one turn, so the start is refused as
/// `pool_budget_exhausted` rather than launched to run out of budget.
const MIN_WORKER_RESERVATION_USD: f64 = 0.05;
/// The typed reason a start is refused with when the ceiling cannot give it
/// the minimum. The coordinator waits for a finish, as after any refusal.
pub(crate) const POOL_BUDGET_EXHAUSTED: &str = "pool_budget_exhausted";
/// How long a pool-wide stop waits for its cancelled workers to exit and hand
/// back before it kills the rest. A worker that took the cancel ends its turn
/// and writes its result well inside this.
const STOP_GRACE: Duration = Duration::from_secs(10);
/// How often a worker's watcher asks whether it is waiting for an answer.
const ASK_POLL_INTERVAL: Duration = Duration::from_secs(1);
/// The approval modes a worker may run under. Stricter modes refuse the run
/// envelope before any ask is raised, so a worker under them does nothing.
const WORKER_APPROVE_MODES: [&str; 2] = ["auto", "auto-review"];

/// The coordinator's declared-verifier variable, never passed to a worker.
const WORKER_WITHHELD_ENV: &str = "BURIN_VERIFY_COMMAND";

/// Adjusts the worker launch command; tests and evals use it to point a
/// worker at a mock model and hermetic state.
#[derive(Clone)]
pub struct WorkerLaunchHook(pub Arc<dyn Fn(&mut Command) + Send + Sync>);

impl fmt::Debug for WorkerLaunchHook {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("WorkerLaunchHook(..)")
    }
}

/// Something the coordinator has to act on: a worker finished, or a worker is
/// waiting for an answer to an approval only its controller can give.
#[derive(Clone, Debug, PartialEq)]
pub enum WorkerEvent {
    Finished {
        id: String,
        goal: Option<String>,
        status: &'static str,
        reason: String,
    },
    WaitingForAnswer {
        id: String,
        goal: Option<String>,
    },
}

impl WorkerEvent {
    /// The fact as one plain line, for the coordinator's transcript.
    pub fn fact(&self) -> String {
        let named = |id: &str, goal: &Option<String>| match goal {
            Some(goal) => format!("Worker {id} (goal {})", goal_label(goal)),
            None => format!("Worker {id}"),
        };
        match self {
            Self::Finished {
                id,
                goal,
                status,
                reason,
            } => format!("{} finished: {status} ({reason}).", named(id, goal)),
            Self::WaitingForAnswer { id, goal } => {
                format!(
                    "{} is waiting for an answer to an approval.",
                    named(id, goal)
                )
            }
        }
    }
}

/// Receives every [`WorkerEvent`]; the run that owns the pool wakes its
/// coordinator with it.
#[derive(Clone)]
pub struct WorkerEventHook(pub Arc<dyn Fn(WorkerEvent) + Send + Sync>);

impl fmt::Debug for WorkerEventHook {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("WorkerEventHook(..)")
    }
}

#[derive(Clone, Debug, Default)]
pub struct WorkersConfig {
    /// The parent run's spend ceiling. `None` refuses every start.
    pub pool_ceiling_usd: Option<f64>,
    /// Where worktrees and worker logs go. Default `$BURIN_HOME/workers`.
    pub root: Option<PathBuf>,
    /// The `burin` binary to launch. Default: this process's executable.
    pub binary: Option<PathBuf>,
    pub launch_hook: Option<WorkerLaunchHook>,
}

impl WorkersConfig {
    /// Whether a start can succeed here: workers need a spend ceiling to
    /// reserve from, and Unix to launch. The one answer to "does this run
    /// offer workers", for the capability list and the run's idling alike.
    pub fn available(&self) -> bool {
        cfg!(unix) && self.pool_ceiling_usd.is_some()
    }
}

pub(crate) struct WorkerPool {
    inner: Arc<PoolInner>,
}

impl fmt::Debug for WorkerPool {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("WorkerPool(..)")
    }
}

struct PoolInner {
    config: WorkersConfig,
    /// Told when a worker finishes or starts waiting for an answer. Set by the
    /// run that owns the pool once it can wake its coordinator.
    on_event: Mutex<Option<WorkerEventHook>>,
    /// Distinguishes this pool's default worker ids from an earlier pool's,
    /// whose worktrees and branches outlive it.
    token: String,
    state: Mutex<PoolState>,
}

#[derive(Default)]
struct PoolState {
    stopped: bool,
    reserved_usd: f64,
    /// Starts admitted by `reserve` whose launch has not finished yet. Each
    /// will either run (and later return its unspent budget) or fail and
    /// return its whole reservation.
    starting: usize,
    seq: u64,
    workers: BTreeMap<String, Arc<Worker>>,
    /// Starts the pool refused, listed beside the workers so a goal whose
    /// start failed stays visibly unmet instead of vanishing from the ledger.
    refused: Vec<Value>,
}

struct Worker {
    id: String,
    goal: Option<String>,
    /// The worker process's id, for an operator or test that has to find it.
    pid: u32,
    task: String,
    branch: String,
    base: String,
    base_sha: String,
    /// The repository the worktree belongs to; finished work merges into its
    /// checked-out branch.
    repo: PathBuf,
    worktree: PathBuf,
    socket: PathBuf,
    result_path: PathBuf,
    stderr_path: PathBuf,
    events_path: PathBuf,
    /// The live spend cap: what the pool has reserved for this worker and
    /// armed as its Harn ceiling. Lowered to make room for a later start and
    /// raised back from a finished worker's refund.
    cap_usd: Mutex<f64>,
    /// The cap it started with; making room never leaves it owed more.
    wanted_usd: f64,
    verify_command: Option<String>,
    started: Instant,
    child: Mutex<Option<Child>>,
    finished: Mutex<Option<WorkerResult>>,
    stop_requested: AtomicBool,
}

/// The context a start needs from the responder.
pub(crate) struct StartContext<'a> {
    pub project_root: &'a Path,
    pub model: Option<String>,
    pub explicit_trust: Option<TrustLevel>,
    /// What the run that owns the pool has spent itself.
    pub parent_spent_usd: f64,
    /// The folders the person let the assistant use, read live from the
    /// ledger. `None` in a project session, whose workers start only in its
    /// own repository.
    pub consented_folders: Option<Vec<PathBuf>>,
}

impl WorkerPool {
    pub(crate) fn new(config: WorkersConfig) -> Self {
        Self {
            inner: Arc::new(PoolInner {
                config,
                on_event: Mutex::new(None),
                token: pool_token(),
                state: Mutex::new(PoolState::default()),
            }),
        }
    }

    pub(crate) fn set_event_hook(&self, hook: Option<WorkerEventHook>) {
        *self.inner.on_event.lock().expect("worker pool poisoned") = hook;
    }

    /// Stop every worker and close the pool to new starts: what the owning
    /// run does the moment its own stop is accepted.
    pub(crate) fn stop_all(&self) -> Value {
        self.stop(None)
            .unwrap_or_else(|error| json!({"error": error}))
    }

    pub(crate) fn dispatch(
        &self,
        op: &str,
        args: &Value,
        context: StartContext<'_>,
    ) -> Result<Value, String> {
        match op {
            "start" => self.start(args, context),
            "list" => Ok(json!({ "workers": self.snapshot(None)? })),
            "status" => self
                .snapshot(Some(required_str(args, "id")?))
                .map(|mut workers| workers.remove(0)),
            "steer" => self.steer(required_str(args, "id")?, required_str(args, "text")?),
            "answer" => self.answer(args),
            "stop" => self.stop(args.get("id").and_then(Value::as_str)),
            "merge" => landing::merge(&self.inner, args),
            other => Err(format!("workers.{other} is not a workers operation")),
        }
    }

    /// The coordinator's own ceiling: the pool ceiling less what its workers
    /// hold. `None` when the pool has no ceiling.
    pub(crate) fn coordinator_ceiling_usd(&self) -> Option<f64> {
        let ceiling = self.inner.config.pool_ceiling_usd?;
        let reserved = self
            .inner
            .state
            .lock()
            .expect("worker pool poisoned")
            .reserved_usd;
        Some((ceiling - reserved).max(0.0))
    }

    /// Start a worker. A refused start that names a goal is recorded, so the
    /// coordinator's ledger still holds that goal, unmet, with the reason.
    fn start(&self, args: &Value, context: StartContext<'_>) -> Result<Value, String> {
        let started = self.try_start(args, context);
        if let Err(reason) = &started {
            if let Some(goal) = start_goal(args) {
                let mut state = self.inner.state.lock().expect("worker pool poisoned");
                let id = format!("refused-{}", state.refused.len() + 1);
                state.refused.push(json!({
                    "id": id,
                    "goal": goal,
                    "state": "refused",
                    "reason": reason,
                    "result": null,
                }));
            }
        }
        started
    }

    fn try_start(&self, args: &Value, context: StartContext<'_>) -> Result<Value, String> {
        if !cfg!(unix) {
            return Err("workers need a Unix control socket; this platform has none".into());
        }
        let task = required_str(args, "task")?.to_string();
        let approve = args
            .get("approve")
            .and_then(Value::as_str)
            .unwrap_or("auto");
        if !WORKER_APPROVE_MODES.contains(&approve) {
            return Err(format!(
                "a worker runs under approve {}; {approve:?} refuses its run before any ask",
                WORKER_APPROVE_MODES.join(" or ")
            ));
        }
        let verify_command = args
            .get("verify_command")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|command| !command.is_empty())
            .map(str::to_string);
        let model = args
            .get("model")
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| context.model.clone());
        let goal = start_goal(args);

        let target = worker_repository(args, &context)?;
        let (id, spend_cap_usd, wanted_usd, clamped) =
            match self.reserve(args, context.parent_spent_usd, None) {
                Err(refused) if refused.starts_with(POOL_BUDGET_EXHAUSTED) => {
                    let Some(room) = budget::make_room(&self.inner, self.share()) else {
                        return Err(refused);
                    };
                    match self.reserve(args, context.parent_spent_usd, Some(room)) {
                        Ok(reserved) => reserved,
                        Err(_) => {
                            // Hand the room straight back to those who made it.
                            budget::give_back(&self.inner, room);
                            return Err(refused);
                        }
                    }
                }
                other => other?,
            };
        // Counted as starting until the launch settles, even if it panics.
        let slot = StartingSlot {
            pool: &self.inner,
            reserved_usd: spend_cap_usd,
        };
        let launched = self.launch(LaunchPlan {
            id: &id,
            goal,
            target,
            task,
            approve,
            model,
            verify_command,
            spend_cap_usd,
            wanted_usd,
            context: &context,
        });
        let mut state = self.inner.state.lock().expect("worker pool poisoned");
        slot.release(&mut state, launched.is_ok());
        match launched {
            Ok(worker) => {
                let worker = Arc::new(worker);
                state.workers.insert(id.clone(), Arc::clone(&worker));
                // The launch ran outside the lock, so the pool may have been
                // stopped meanwhile. Its stop could not see this worker; the
                // start stops it instead of letting it outlive the pool.
                let stopped_meanwhile = state.stopped;
                drop(state);
                append_event(
                    &worker.events_path,
                    json!({
                        "event": "started",
                        "id": id,
                        "goal": worker.goal,
                        "branch": worker.branch,
                        "pid": worker.pid,
                    }),
                );
                spawn_watcher(Arc::clone(&self.inner), Arc::clone(&worker));
                if stopped_meanwhile {
                    let delivery = stop_worker(&worker);
                    settle(&self.inner, std::slice::from_ref(&worker));
                    return Err(format!(
                        "the worker pool was stopped while worker {id} started, so it stopped that \
                         worker too ({delivery})"
                    ));
                }
                let mut summary = worker.summary();
                summary["clamped"] = json!(clamped);
                Ok(summary)
            }
            Err(error) => Err(error),
        }
    }

    fn launch(&self, plan: LaunchPlan<'_>) -> Result<Worker, String> {
        let repo = plan.target.repo.clone();
        // Workers start where `merge` lands: the checked-out commit, with every
        // merged worker's work in it. A worker re-queued after a conflict
        // therefore builds on what the others already landed.
        let base_sha = git(&repo, &["rev-parse", "--verify", "HEAD^{commit}"])
            .map_err(|error| format!("workers start from the checked-out commit: {error}"))?;
        // The branch the checkout is on, or HEAD when it is detached.
        let base = git(&repo, &["symbolic-ref", "--short", "-q", "HEAD"])
            .unwrap_or_else(|_| "HEAD".to_string());

        let root = self.pool_root(&repo)?;
        let worktree = root.join(plan.id);
        if worktree.exists() {
            return Err(format!(
                "{} already exists; pick another worker id",
                worktree.display()
            ));
        }
        let logs = root.join(".runs");
        std::fs::create_dir_all(&logs)
            .map_err(|error| format!("create {}: {error}", logs.display()))?;
        let branch = format!("burin-worker/{}", plan.id);
        // The person's answer about the folder that admits the repository
        // covers it here, as it does for the worker's own trust.
        let admitted_by = plan
            .target
            .consented_folder
            .clone()
            .unwrap_or_else(|| repo.clone());
        let change = |args: &[&str]| {
            run_git(
                burin_tui_util::project_git::project_git_change_within(&repo, &admitted_by)?,
                args,
            )
        };
        change(&[
            "worktree",
            "add",
            "--quiet",
            "-b",
            &branch,
            &worktree.to_string_lossy(),
            &base_sha,
        ])?;
        let worktree = std::fs::canonicalize(&worktree).unwrap_or(worktree);
        let checkout = Checkout {
            worktree: worktree.clone(),
            branch: branch.clone(),
            base,
            base_sha,
            logs,
        };
        let spawned = self.spawn_worker(plan, &repo, checkout);
        if spawned.is_err() {
            // Leave nothing behind a failed start, so the same id can be
            // retried and no orphan branch accumulates.
            let _ = change(&["worktree", "remove", "--force", &worktree.to_string_lossy()]);
            let _ = change(&["branch", "-D", &branch]);
        }
        spawned
    }

    fn spawn_worker(
        &self,
        plan: LaunchPlan<'_>,
        repo: &Path,
        checkout: Checkout,
    ) -> Result<Worker, String> {
        let Checkout {
            worktree,
            branch,
            base,
            base_sha,
            logs,
        } = checkout;
        let trust_flag = match &plan.target.consented_folder {
            Some(folder) => worker_trust(&worktree, folder, None)?,
            None => worker_trust(&worktree, repo, plan.context.explicit_trust)?,
        };

        let socket = socket_path()?;
        let result_path = logs.join(format!("{}.result.json", plan.id));
        let stderr_path = logs.join(format!("{}.stderr.log", plan.id));
        let binary = match &self.inner.config.binary {
            Some(binary) => binary.clone(),
            None => std::env::current_exe()
                .map_err(|error| format!("locate the burin binary: {error}"))?,
        };
        let mut command = Command::new(binary);
        command
            .arg("headless")
            .arg("--project")
            .arg(&worktree)
            .arg("--print-json");
        if trust_flag {
            command.arg("--trust-workspace");
        }
        command
            .args(["agent", "--approve", plan.approve, "--no-web"])
            .arg("--max-spend-usd")
            .arg(plan.spend_cap_usd.to_string())
            .arg("--control-socket")
            .arg(&socket)
            // Its standard input is a pipe only this process holds, so the
            // worker stops itself the moment this process is gone, even when
            // it is killed and never runs its own stop.
            .arg("--exit-with-controller")
            .arg("--task")
            .arg(&plan.task);
        if let Some(model) = &plan.model {
            command.arg("--model").arg(model);
        }
        // A required check, not `--verify-command`: the declared verifier is a
        // possible eval oracle the completion gate never runs, so a worker given
        // it could finish with no proof. A required check is run at every stop
        // and lands on the receipt this pool classifies from.
        if let Some(verify) = &plan.verify_command {
            command.arg("--required-check").arg(verify);
        }
        // The coordinator's own declared verifier, read by headless from this
        // variable (`session_goal_input::VERIFY_COMMAND_ENV`), proves the whole
        // task and may be a secret eval oracle. A worker proves its unit with
        // the required check above, so it never inherits the coordinator's.
        command.env_remove(WORKER_WITHHELD_ENV);
        if let Some(hook) = &self.inner.config.launch_hook {
            (hook.0)(&mut command);
        }
        let stdout = File::create(&result_path)
            .map_err(|error| format!("create {}: {error}", result_path.display()))?;
        let stderr = File::create(&stderr_path)
            .map_err(|error| format!("create {}: {error}", stderr_path.display()))?;
        command
            .current_dir(&worktree)
            .stdin(Stdio::piped())
            .stdout(stdout)
            .stderr(stderr);
        // The pipe's write end stays inside `child` until the worker is
        // reaped; nothing is ever written to it.
        let child = command
            .spawn()
            .map_err(|error| format!("launch worker {}: {error}", plan.id))?;
        Ok(Worker {
            id: plan.id.to_string(),
            goal: plan.goal,
            pid: child.id(),
            task: plan.task,
            branch,
            base,
            base_sha,
            repo: repo.to_path_buf(),
            worktree,
            socket,
            result_path,
            stderr_path,
            events_path: logs.join("events.jsonl"),
            cap_usd: Mutex::new(plan.spend_cap_usd),
            wanted_usd: plan.wanted_usd,
            verify_command: plan.verify_command,
            started: Instant::now(),
            child: Mutex::new(Some(child)),
            finished: Mutex::new(None),
            stop_requested: AtomicBool::new(false),
        })
    }

    fn pool_root(&self, repo: &Path) -> Result<PathBuf, String> {
        let base = match &self.inner.config.root {
            Some(root) => root.clone(),
            None => burin_tui_util::paths::burin_home()
                .ok_or("no Burin home directory for worker worktrees")?
                .join("workers"),
        };
        let name = repo
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_else(|| "repo".to_string());
        let root = base.join(name);
        std::fs::create_dir_all(&root)
            .map_err(|error| format!("create {}: {error}", root.display()))?;
        Ok(root)
    }

    fn worker(&self, id: &str) -> Result<Arc<Worker>, String> {
        self.inner
            .state
            .lock()
            .expect("worker pool poisoned")
            .workers
            .get(id)
            .cloned()
            .ok_or_else(|| format!("no worker {id} in this pool"))
    }

    fn snapshot(&self, id: Option<&str>) -> Result<Vec<Value>, String> {
        let (workers, refused): (Vec<Arc<Worker>>, Vec<Value>) = match id {
            Some(id) => (vec![self.worker(id)?], Vec::new()),
            None => {
                let state = self.inner.state.lock().expect("worker pool poisoned");
                (
                    state.workers.values().cloned().collect(),
                    state.refused.clone(),
                )
            }
        };
        let mut listed: Vec<Value> = workers
            .iter()
            .map(|worker| {
                reap(&self.inner, worker);
                let mut summary = worker.summary();
                if summary["state"] == json!("running") {
                    match control_client::call(
                        &worker.socket,
                        CONTROL_TIMEOUT,
                        method::SESSION_LIST,
                        json!({}),
                    ) {
                        Ok(live) => summary["live"] = live,
                        Err(error) => summary["live_error"] = json!(error),
                    }
                }
                summary
            })
            .collect();
        listed.extend(refused);
        Ok(listed)
    }

    fn steer(&self, id: &str, text: &str) -> Result<Value, String> {
        if text.trim().is_empty() {
            return Err("a steer needs non-empty text".into());
        }
        let worker = self.worker(id)?;
        let session_id = worker.session_id()?;
        let inserted = control_client::call(
            &worker.socket,
            CONTROL_TIMEOUT,
            method::SESSION_PROMPT,
            session_prompt_delivery_params(
                &session_id,
                PromptDelivery::Steer,
                vec![json!({"type": "text", "text": text})],
                None,
                None,
            ),
        )?;
        let message_id = prompt_delivery_receipt(&inserted)
            .ok_or("the worker's steer receipt had no messageId")?;
        Ok(json!({"id": id, "delivery": "steer", "message_id": message_id}))
    }

    fn answer(&self, args: &Value) -> Result<Value, String> {
        let worker = self.worker(required_str(args, "id")?)?;
        let request_id = required_str(args, "request_id")?;
        let allow = match required_str(args, "outcome")? {
            "allow" => true,
            "deny" => false,
            other => return Err(format!("outcome must be allow or deny, not {other:?}")),
        };
        let answered =
            control_client::answer_ask(&worker.socket, CONTROL_TIMEOUT, request_id, allow)?;
        Ok(json!({"id": worker.id, "answer": answered}))
    }

    fn stop(&self, id: Option<&str>) -> Result<Value, String> {
        let targets: Vec<Arc<Worker>> = match id {
            Some(id) => vec![self.worker(id)?],
            None => {
                let mut state = self.inner.state.lock().expect("worker pool poisoned");
                state.stopped = true;
                state.workers.values().cloned().collect()
            }
        };
        let receipts: Vec<Value> = targets
            .iter()
            .map(|worker| json!({"id": worker.id, "delivery": stop_worker(worker)}))
            .collect();
        // The owning run ends right after a pool-wide stop, and its watcher
        // threads with it, so record every worker's result here.
        if id.is_none() {
            settle(&self.inner, &targets);
        }
        Ok(json!({"pool_stopped": id.is_none(), "workers": receipts}))
    }
}

impl Drop for WorkerPool {
    fn drop(&mut self) {
        let workers: Vec<Arc<Worker>> = {
            let mut state = match self.inner.state.lock() {
                Ok(state) => state,
                Err(poisoned) => poisoned.into_inner(),
            };
            state.stopped = true;
            state.workers.values().cloned().collect()
        };
        for worker in &workers {
            stop_worker(worker);
        }
        settle(&self.inner, &workers);
    }
}

/// One start admitted by `reserve` and still launching, and the one owner of
/// its refund. Released under the pool lock, it ends the count and, unless the
/// worker launched, returns the reservation; a launch that panics does both on
/// drop.
struct StartingSlot<'a> {
    pool: &'a PoolInner,
    reserved_usd: f64,
}

impl StartingSlot<'_> {
    fn release(self, state: &mut PoolState, launched: bool) {
        state.starting -= 1;
        if !launched {
            state.reserved_usd -= self.reserved_usd;
        }
        std::mem::forget(self);
    }
}

impl Drop for StartingSlot<'_> {
    fn drop(&mut self) {
        let mut state = self
            .pool
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        state.starting -= 1;
        state.reserved_usd -= self.reserved_usd;
    }
}

/// Wait for stopped workers to exit, killing any still running after
/// [`STOP_GRACE`], and record each one's result. A worker stopped with its
/// owner is then a `stopped` result with its spend and diff, never a worker
/// with no result at all.
fn settle(pool: &PoolInner, workers: &[Arc<Worker>]) {
    // `reap` reports a worker finished as soon as any thread took its exit,
    // which may be its watcher still classifying, so wait for the result.
    let recorded = |worker: &Arc<Worker>| {
        reap(pool, worker)
            && worker
                .finished
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .is_some()
    };
    let mut pending: Vec<&Arc<Worker>> = workers.iter().collect();
    let mut deadline = Instant::now() + STOP_GRACE;
    let mut killed = false;
    loop {
        pending.retain(|worker| !recorded(worker));
        if pending.is_empty() {
            return;
        }
        if Instant::now() >= deadline {
            if killed {
                return;
            }
            for worker in &pending {
                if let Some(child) = worker
                    .child
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .as_mut()
                {
                    let _ = child.kill();
                }
            }
            killed = true;
            deadline = Instant::now() + CONTROL_TIMEOUT;
        }
        std::thread::sleep(REAP_INTERVAL);
    }
}

/// The worktree a start created, which a failed start removes again.
struct Checkout {
    worktree: PathBuf,
    branch: String,
    base: String,
    base_sha: String,
    logs: PathBuf,
}

struct LaunchPlan<'a> {
    id: &'a str,
    goal: Option<String>,
    target: WorkerRepository,
    task: String,
    approve: &'a str,
    model: Option<String>,
    verify_command: Option<String>,
    spend_cap_usd: f64,
    wanted_usd: f64,
    context: &'a StartContext<'a>,
}

impl Worker {
    fn summary(&self) -> Value {
        let finished = self
            .finished
            .lock()
            .expect("worker result poisoned")
            .clone();
        json!({
            "id": self.id,
            "goal": self.goal,
            "pid": self.pid,
            "task": self.task,
            "state": if finished.is_some() { "finished" } else { "running" },
            "branch": self.branch,
            "base": self.base,
            "base_sha": self.base_sha,
            "worktree": self.worktree,
            "spend_cap_usd": self.cap_usd(),
            "result_path": self.result_path,
            "stderr_path": self.stderr_path,
            "events_path": self.events_path,
            "merged": finished.is_some() && landing::branch_merged(self),
            "result": finished,
        })
    }

    fn cap_usd(&self) -> f64 {
        *self.cap_usd.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn session_id(&self) -> Result<String, String> {
        let status = control_client::call(
            &self.socket,
            CONTROL_TIMEOUT,
            method::SESSION_LIST,
            json!({}),
        )?;
        status
            .get("sessionId")
            .and_then(Value::as_str)
            .map(str::to_string)
            .ok_or_else(|| {
                format!(
                    "worker {} has no session yet (state {})",
                    self.id,
                    status.get("state").and_then(Value::as_str).unwrap_or("?")
                )
            })
    }
}

/// Stop one worker and say how: `accepted` (its run took the cancel),
/// `killed` (it could not take one), or `already_finished`.
fn stop_worker(worker: &Worker) -> &'static str {
    worker.stop_requested.store(true, Ordering::SeqCst);
    if worker
        .child
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .is_none()
    {
        return "already_finished";
    }
    let cancelled = worker.session_id().and_then(|session_id| {
        control_client::call(
            &worker.socket,
            CONTROL_TIMEOUT,
            method::SESSION_CANCEL,
            session_cancel_params(&session_id),
        )
    });
    if let Ok(receipt) = cancelled {
        if receipt.get("delivery").and_then(Value::as_str) == Some("accepted") {
            return "accepted";
        }
    }
    let mut child = worker.child.lock().unwrap_or_else(PoisonError::into_inner);
    match child.as_mut() {
        Some(child) => {
            let _ = child.kill();
            "killed"
        }
        None => "already_finished",
    }
}

/// Watch one worker until it finishes, telling the pool's owner when it starts
/// waiting for an answer and when it finishes. Only the watcher tells, so each
/// event is told once.
fn spawn_watcher(pool: Arc<PoolInner>, worker: Arc<Worker>) {
    std::thread::Builder::new()
        .name(format!("burin-worker-{}", worker.id))
        .spawn(move || {
            let mut asks_seen: Vec<String> = Vec::new();
            let mut last_ask_poll = Instant::now();
            while !reap(&pool, &worker) {
                if last_ask_poll.elapsed() >= ASK_POLL_INTERVAL {
                    last_ask_poll = Instant::now();
                    let asks = pending_ask_ids(&worker);
                    if asks.iter().any(|ask| !asks_seen.contains(ask)) {
                        pool.tell(WorkerEvent::WaitingForAnswer {
                            id: worker.id.clone(),
                            goal: worker.goal.clone(),
                        });
                    }
                    asks_seen = asks;
                }
                std::thread::sleep(REAP_INTERVAL);
            }
            // Another thread's `reap` may still be classifying the result.
            let deadline = Instant::now() + CONTROL_TIMEOUT;
            let result = loop {
                let result = worker
                    .finished
                    .lock()
                    .expect("worker result poisoned")
                    .clone();
                if result.is_some() || Instant::now() >= deadline {
                    break result;
                }
                std::thread::sleep(REAP_INTERVAL);
            };
            if let Some(result) = result {
                pool.tell(WorkerEvent::Finished {
                    id: worker.id.clone(),
                    goal: worker.goal.clone(),
                    status: result.status.as_str(),
                    reason: result.reason.clone(),
                });
            }
        })
        .ok();
}

/// The request ids of the approvals a running worker is waiting on.
fn pending_ask_ids(worker: &Worker) -> Vec<String> {
    control_client::call(
        &worker.socket,
        CONTROL_TIMEOUT,
        method::SESSION_LIST,
        json!({}),
    )
    .ok()
    .and_then(|live| live.get("pendingAsks").and_then(Value::as_array).cloned())
    .unwrap_or_default()
    .iter()
    .filter_map(|ask| ask.get("requestId").and_then(Value::as_str))
    .map(str::to_string)
    .collect()
}

impl PoolInner {
    fn tell(&self, event: WorkerEvent) {
        let hook = self.on_event.lock().expect("worker pool poisoned").clone();
        if let Some(hook) = hook {
            (hook.0)(event);
        }
    }
}

/// Record the result once the worker's process exited. Returns whether it
/// has finished.
fn reap(pool: &PoolInner, worker: &Worker) -> bool {
    let exit = {
        let mut child = worker.child.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(running) = child.as_mut() else {
            return true;
        };
        match running.try_wait() {
            Ok(Some(status)) => {
                *child = None;
                status.code()
            }
            Ok(None) => return false,
            Err(_) => {
                *child = None;
                None
            }
        }
    };
    let envelope = std::fs::read_to_string(&worker.result_path)
        .ok()
        .and_then(|text| serde_json::from_str::<Value>(text.trim()).ok());
    let result = outcome::classify(
        envelope.as_ref(),
        outcome::WorkerFacts {
            stop_requested: worker.stop_requested.load(Ordering::SeqCst),
            exit_code: exit,
            wall_ms: u64::try_from(worker.started.elapsed().as_millis()).unwrap_or(u64::MAX),
            branch: worker.branch.clone(),
            landing: landing::keep_work_on_worker_branch(worker),
            diff: diff_stat(&worker.worktree, &worker.base_sha, &worker.branch),
            verify_command: worker.verify_command.clone(),
            pool_limited: worker.cap_usd() < worker.wanted_usd - 1e-9,
        },
    );
    // Return what the worker did not spend, first to the running workers
    // that made room for a later start. An unpriced worker keeps its whole
    // reservation: an unknown spend is not a zero one.
    let unspent = result
        .spend_usd
        .map(|spent| (worker.cap_usd() - spent).max(0.0));
    if let Some(unspent) = unspent {
        pool.state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .reserved_usd -= unspent;
    }
    let _ = std::fs::remove_file(&worker.socket);
    append_event(
        &worker.events_path,
        // The whole classified result, so a reader of the events file (an
        // eval, a later session) keeps it after this process is gone.
        json!({
            "event": "finished",
            "id": worker.id,
            "goal": worker.goal,
            "status": result.status,
            "result": result,
        }),
    );
    *worker
        .finished
        .lock()
        .unwrap_or_else(PoisonError::into_inner) = Some(result);
    // Once it reads finished, so the refund goes only to workers still running.
    if let Some(unspent) = unspent {
        budget::give_back(pool, unspent);
    }
    true
}

/// The worker inherits the parent's trust, and never more of it: the parent's
/// explicit `--trust-workspace`, or a positive derived-trust grant for a
/// worktree made from a checkout the ledger trusts. A parent that reads its
/// workspace as data starts no workers, and a worker that would be held
/// read-only is refused rather than launched.
fn worker_trust(
    worktree: &Path,
    repo: &Path,
    explicit: Option<TrustLevel>,
) -> Result<bool, String> {
    match explicit {
        Some(TrustLevel::Trusted) => return Ok(true),
        Some(TrustLevel::Untrusted) => {
            return Err(
                "this run reads its workspace as data, so it cannot start workers that write"
                    .into(),
            )
        }
        None => {}
    }
    let grant = burin_tui_permissions::grant_derived_workspace_trust(
        &worktree.to_string_lossy(),
        &repo.to_string_lossy(),
        "workers.start",
    )
    .map_err(|error| format!("the worker's worktree would be read-only: {error}"))?;
    if grant.get("granted").and_then(Value::as_bool) == Some(true) {
        Ok(false)
    } else {
        Err(format!(
            "the worker's worktree would be read-only: {}; trust this project first",
            grant
                .get("reason")
                .and_then(Value::as_str)
                .unwrap_or("trust was not granted")
        ))
    }
}

/// A worker's control socket path. Under `/tmp`, not `$TMPDIR`: a socket
/// address has a hard byte ceiling, and `$TMPDIR` alone is about forty-nine
/// bytes on macOS and longer still under a scrubbed test or sandbox root.
///
/// Named by a process-wide counter, not the pool's own sequence: one process
/// can hold several pools (a responder per session), and two workers that
/// shared a path would make the second run refuse to bind.
fn socket_path() -> Result<PathBuf, String> {
    static NEXT_SOCKET: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    let seq = NEXT_SOCKET.fetch_add(1, Ordering::Relaxed);
    let base = if cfg!(unix) {
        PathBuf::from("/tmp")
    } else {
        std::env::temp_dir()
    };
    let dir = base.join(format!("burin-workers-{}", std::process::id()));
    std::fs::create_dir_all(&dir).map_err(|error| format!("create {}: {error}", dir.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
    }
    let path = dir.join(format!("{seq}.sock"));
    // `sun_path` is 104 bytes on macOS and 108 on Linux.
    if path.as_os_str().len() >= 100 {
        return Err(format!("{} is too long for a Unix socket", path.display()));
    }
    Ok(path)
}

fn git(dir: &Path, args: &[&str]) -> Result<String, String> {
    run_git(burin_tui_util::project_git::project_git(dir), args)
}

fn run_git(mut command: std::process::Command, args: &[&str]) -> Result<String, String> {
    let output = command
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|error| format!("run git {}: {error}", args.join(" ")))?;
    if !output.status.success() {
        return Err(format!(
            "git {} failed: {}",
            args.join(" "),
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

/// The repository a worker starts in, and the consented folder that admits it.
struct WorkerRepository {
    repo: PathBuf,
    /// The trusted folder the worker's derived trust names as its parent.
    /// `None` in a project session, where the repository itself is.
    consented_folder: Option<PathBuf>,
}

/// Admit a start's `folder` before anything is reserved or created.
///
/// A project session starts workers in its own repository only. The assistant
/// starts them in a repository inside a folder the person consented to, and
/// never in one whose checkout reaches outside that folder.
fn worker_repository(args: &Value, context: &StartContext<'_>) -> Result<WorkerRepository, String> {
    use burin_tui_permissions::permission_policy::folder_consent;
    let home = burin_tui_util::paths::home_dir();
    let requested = args
        .get("folder")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|folder| !folder.is_empty());
    let Some(consented) = &context.consented_folders else {
        let repo = git_toplevel(context.project_root)?;
        if let Some(folder) = requested {
            let resolved = folder_consent::resolve_folder(folder, home.as_deref())
                .map_err(|error| error.to_string())?;
            if git_toplevel(&resolved).ok() != Some(repo.clone()) {
                return Err(format!(
                    "this session starts workers only in {}",
                    folder_consent::shown(&repo, home.as_deref())
                ));
            }
        }
        return Ok(WorkerRepository {
            repo,
            consented_folder: None,
        });
    };
    let folder = match requested {
        Some(folder) => folder_consent::resolve_folder(folder, home.as_deref())
            .map_err(|error| error.to_string())?,
        None => context.project_root.to_path_buf(),
    };
    let shown = folder_consent::shown(&folder, home.as_deref());
    let Some(root) = folder_consent::containing_folder(&folder, consented) else {
        let allowed = consented
            .iter()
            .map(|root| folder_consent::shown(root, home.as_deref()))
            .collect::<Vec<_>>();
        return Err(if allowed.is_empty() {
            format!(
                "{shown} is not a folder the person let Burin use, and no folders are allowed yet. \
                 They can allow one by saying \"add {shown}\"."
            )
        } else {
            format!(
                "{shown} is not one of the folders the person let Burin use ({}). \
                 They can allow it by saying \"add {shown}\".",
                allowed.join(", ")
            )
        });
    };
    let repo = git_toplevel(&folder)?;
    let repo = std::fs::canonicalize(&repo).unwrap_or(repo);
    if !repo.starts_with(root) {
        return Err(format!(
            "the repository at {} is larger than the folder the person allowed ({}); \
             a worker there could change files outside it",
            folder_consent::shown(&repo, home.as_deref()),
            folder_consent::shown(root, home.as_deref())
        ));
    }
    // The explicitly trusted launch folder is consented for this session only
    // (`session_consented_folders`), so a worker there inherits the launch's
    // `--trust-workspace` like a project session's worker; it has no ledger
    // entry to derive trust from.
    let launch = (context.explicit_trust == Some(TrustLevel::Trusted))
        .then(|| {
            folder_consent::admit_folder(&context.project_root.to_string_lossy(), home.as_deref())
                .ok()
        })
        .flatten();
    Ok(WorkerRepository {
        repo,
        consented_folder: (launch.as_ref() != Some(root)).then(|| root.clone()),
    })
}

fn git_toplevel(project_root: &Path) -> Result<PathBuf, String> {
    git(project_root, &["rev-parse", "--show-toplevel"])
        .map(PathBuf::from)
        .map_err(|error| format!("workers need a git repository: {error}"))
}

/// What landed is what the worker branch holds over the start commit; edits
/// left in the worktree are counted apart, because no merge of the branch
/// carries them.
fn diff_stat(worktree: &Path, base_sha: &str, branch: &str) -> Option<DiffStat> {
    let landed = format!("{base_sha}..refs/heads/{branch}");
    let shortstat = git(worktree, &["diff", "--shortstat", &landed]).ok()?;
    let number_before = |label: &str| -> u64 {
        shortstat
            .split(',')
            .find(|part| part.contains(label))
            .and_then(|part| part.split_whitespace().next())
            .and_then(|n| n.parse().ok())
            .unwrap_or(0)
    };
    let commits = git(worktree, &["rev-list", "--count", &landed])
        .ok()?
        .parse()
        .ok()?;
    let uncommitted = git(
        worktree,
        &["status", "--porcelain", "--untracked-files=all"],
    )
    .ok()?
    .lines()
    .filter(|line| line.get(3..).is_some_and(|path| !is_burin_state(path)))
    .count() as u64;
    Some(DiffStat {
        files_changed: number_before("changed"),
        insertions: number_before("insertion"),
        deletions: number_before("deletion"),
        commits,
        uncommitted,
    })
}

/// Run state a headless run writes into its own project, not work.
fn is_burin_state(path: &str) -> bool {
    [".burin/", ".harn/", ".harn-runs/"]
        .iter()
        .any(|prefix| path.starts_with(prefix))
}

fn append_event(path: &Path, mut event: Value) {
    let ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis() as u64)
        .unwrap_or(0);
    event["at_ms"] = json!(ms);
    if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(path) {
        let _ = writeln!(file, "{event}");
    }
}

/// Milliseconds since the epoch in base 36, then this process's pool number:
/// short, and distinct per pool.
fn pool_token() -> String {
    static POOLS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let pool = POOLS.fetch_add(1, Ordering::Relaxed);
    let mut ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis())
        .unwrap_or(0);
    let mut digits = Vec::new();
    loop {
        digits.push(char::from_digit((ms % 36) as u32, 36).unwrap_or('0'));
        ms /= 36;
        if ms == 0 {
            break;
        }
    }
    let stamp: String = digits.iter().rev().collect();
    format!("{stamp}{pool}")
}

/// The coordinator's name for what a worker delivers. Opaque here: the
/// coordinator's goal ledger groups workers by it, so it is the goal's
/// identity and is kept whole. Only display shortens it, via `goal_label`.
fn start_goal(args: &Value) -> Option<String> {
    args.get("goal")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|goal| !goal.is_empty())
        .map(str::to_string)
}

/// A goal shortened for a one-line transcript fact.
fn goal_label(goal: &str) -> String {
    const LABEL_CHARS: usize = 120;
    if goal.chars().count() <= LABEL_CHARS {
        return goal.to_string();
    }
    let cut: String = goal.chars().take(LABEL_CHARS).collect();
    format!("{cut}...")
}

fn required_str<'a>(args: &'a Value, key: &str) -> Result<&'a str, String> {
    args.get(key)
        .and_then(Value::as_str)
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| format!("workers needs a non-empty `{key}`"))
}

#[cfg(test)]
#[path = "workers/pool_tests.rs"]
mod tests;
