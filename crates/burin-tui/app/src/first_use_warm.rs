//! Compile the bundled pipeline while a new person is still setting up.
//!
//! The first turn on a fresh machine compiles the whole bundled Harn pipeline
//! graph into Harn's shared bytecode cache before the model is asked anything.
//! That is tens of seconds on a release build, and it lands on the first
//! message. Once the session is open, the person still spends time on the
//! workspace trust card and typing, so the compile runs then
//! instead. It starts only after session start, which compiles too, so the
//! two never compete for the window to appear.
//!
//! The warm is one child of this same executable running one headless agent
//! turn against a recorded model reply in a throwaway project. That is the
//! exact path the first prompt takes, so it writes the exact cache entries the
//! first prompt looks up. `harn precompile` does not: it writes artifacts by
//! file name beside the sources or under `--out`, not into the shared cache,
//! and it compiles every `.harn` file in the tree rather than the graph a turn
//! reaches. A child rather than a second in-process engine, because Harn reads
//! its roots (`HARN_STATE_DIR`, `HARN_PROJECT_ROOT`, the run directory) from
//! the process environment, which the interactive session already runs on.
//!
//! The first prompt is never held for the warm; it stops the warm instead.
//! Harn caches each module on its own and its writes are atomic, so a prompt
//! sent mid-warm reuses every module the warm has written and compiles only
//! the rest itself, without a second compiler competing for the CPU.
//!
//! Scratch directories live under `~/.burin/first-use-warm/`. A Burin killed
//! outright cannot remove its own, so each start sweeps the stale ones.
//!
//! The child gets no credentials, no network model, and nothing of the
//! person's: a temporary project, Burin home and Harn state, all removed when
//! it ends. It only shares the bytecode cache, which is the point.
//!
//! A stamp in the cache directory, keyed by this binary and its compiler,
//! records a warm that reached wrap-up. Removing the cache removes the
//! stamp, so a later start warms again; a stale stamp costs only the old slow
//! first turn.

use std::hash::{DefaultHasher, Hash, Hasher};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime};

/// Longest the warm may run. A cold release build takes about 17 s; an
/// unoptimized one under load has taken 100 s. Past this the child is stopped.
pub const WARM_CEILING: Duration = Duration::from_secs(120);

const POLL_INTERVAL: Duration = Duration::from_millis(100);

/// The child's `--print-json` report, inside its scratch directory.
const REPORT_FILE: &str = "report.json";

/// Burin-owned parent of every warm's scratch directory, under the Burin home
/// so it is never a directory another account on the machine can share.
const SCRATCH_ROOT: &str = "first-use-warm";
const SCRATCH_PREFIX: &str = "run-";

/// A scratch directory older than this outlived its warm: the watcher stops a
/// child at [`WARM_CEILING`], so only a Burin that was killed outright (a
/// terminal hangup) leaves one behind.
const STALE_SCRATCH_AFTER: Duration = Duration::from_secs(300);

/// The one recorded model reply the warm turn receives. It finishes the turn
/// without a tool call, so the child never touches a file.
const WARM_REPLY: &str =
    "{\"match\":\"*\",\"consume_match\":false,\"text\":\"Ready.\\n\\n<done>##DONE##</done>\"}\n";

/// A privacy choice for the child's own Burin home, so it never stops to ask.
/// It reaches no provider either way: every model call is the recorded reply.
const WARM_CONFIG: &str =
    "{\"privacy\":{\"inferenceReach\":\"localOnly\",\"allowTrainingDiscounts\":false}}\n";

/// Variables the interactive process may hold that would point the child at
/// the person's project, state, credentials or an operator's replay.
const WITHHELD_ENV: [&str; 8] = [
    "HARN_PROJECT_ROOT",
    "HARN_RUN_DIR",
    "HARN_HARNESS",
    "BURIN_LLM_MOCK_PATH",
    "BURIN_EVAL_ENV_FILE",
    "BURIN_EVAL_DOTENV_PATH",
    "BURIN_PIPELINE",
    "BURIN_PIPELINE_INPUT_JSON",
];

/// How the warm ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WarmOutcome {
    /// The child's turn reached wrap-up; the cache now holds the pipeline.
    Finished,
    /// The child exited before wrap-up, was stopped by its owner,
    /// or could not be watched.
    Failed,
    /// The child ran past its ceiling and was stopped.
    TimedOut,
}

type ChildSlot = Arc<Mutex<Option<Child>>>;

/// A warm in flight. Dropping it stops the child and waits for its scratch
/// files to be removed, so quitting Burin leaves nothing running behind it.
pub struct FirstUseWarm {
    child: ChildSlot,
    watcher: Option<JoinHandle<WarmOutcome>>,
}

impl FirstUseWarm {
    /// Start a warm when this binary's pipeline has not been compiled into
    /// the shared cache yet. `None` when the cache is warm, disabled, or the
    /// child cannot be started; startup never waits on or fails for this.
    pub fn start_if_cold() -> Option<Self> {
        let scratch_root = burin_tui_util::paths::burin_home()?.join(SCRATCH_ROOT);
        sweep_stale_scratch(&scratch_root, SystemTime::now());
        let cache = burin_tui_engine::bytecode_cache::shared()?;
        let pipeline_root = burin_tui_util::paths::resolve_pipelines_root()?;
        let stamp = stamp_path(&cache.dir, &cache.compiler_identity, &pipeline_root);
        if stamp.exists() {
            return None;
        }
        let executable = std::env::current_exe().ok()?;
        std::fs::create_dir_all(&scratch_root).ok()?;
        let scratch = tempfile::Builder::new()
            .prefix(SCRATCH_PREFIX)
            .tempdir_in(&scratch_root)
            .ok()?;
        let command = warm_command(&executable, scratch.path()).ok()?;
        Self::spawn(command, scratch, WARM_CEILING, Some(stamp))
    }

    /// Spawn `command` and watch it on a thread of its own. `scratch` holds
    /// the child's report and is removed once the child is gone; `stamp` is
    /// written only when the report shows the turn reached wrap-up.
    fn spawn(
        mut command: Command,
        scratch: tempfile::TempDir,
        ceiling: Duration,
        stamp: Option<PathBuf>,
    ) -> Option<Self> {
        let child: ChildSlot = Arc::new(Mutex::new(Some(command.spawn().ok()?)));
        let watched = Arc::clone(&child);
        let watcher = std::thread::Builder::new()
            .name("first-use-warm".into())
            .spawn(move || {
                let outcome = watch(&watched, ceiling, &scratch.path().join(REPORT_FILE));
                drop(scratch);
                if outcome == WarmOutcome::Finished {
                    if let Some(stamp) = stamp {
                        // Only its existence is read, so an empty create
                        // cannot be torn.
                        let _ = std::fs::write(&stamp, b"");
                    }
                }
                outcome
            });
        match watcher {
            Ok(watcher) => Some(Self {
                child,
                watcher: Some(watcher),
            }),
            Err(_) => {
                stop_child(&child);
                None
            }
        }
    }

    /// Stop the child now, without waiting for its scratch files to go; the
    /// watcher removes them on its own thread. For the first turn: from then
    /// on the warm only competes with it, and every module it already wrote
    /// stays in the cache.
    pub fn stop(mut self) {
        stop_child(&self.child);
        self.watcher.take();
    }

    /// Stop the child if it is still running and wait for the watcher.
    fn finish(&mut self) -> WarmOutcome {
        stop_child(&self.child);
        self.watcher
            .take()
            .and_then(|watcher| watcher.join().ok())
            .unwrap_or(WarmOutcome::Failed)
    }
}

impl Drop for FirstUseWarm {
    fn drop(&mut self) {
        self.finish();
    }
}

/// Remove scratch directories a killed Burin left behind. Only real
/// directories named by [`SCRATCH_PREFIX`] directly inside `root` are touched;
/// a symlink or anything else is left alone.
fn sweep_stale_scratch(root: &Path, now: SystemTime) {
    let Ok(entries) = std::fs::read_dir(root) else {
        return;
    };
    for entry in entries.flatten() {
        if !entry
            .file_name()
            .to_string_lossy()
            .starts_with(SCRATCH_PREFIX)
        {
            continue;
        }
        let path = entry.path();
        let Ok(metadata) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        let stale = metadata
            .modified()
            .ok()
            .and_then(|modified| now.duration_since(modified).ok())
            .is_some_and(|age| age >= STALE_SCRATCH_AFTER);
        if metadata.is_dir() && stale {
            let _ = std::fs::remove_dir_all(&path);
        }
    }
}

/// A model reply alone is not enough: the completion check and wrap-up load
/// their modules after it. The completion receipt is written last, so a report
/// carrying one means the turn compiled everything a first turn reaches.
fn turn_reached_wrap_up(report: &Path) -> bool {
    burin_tui_durable_file::read(report)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        .is_some_and(|report| {
            report
                .pointer("/completion_receipt/schema")
                .is_some_and(serde_json::Value::is_string)
        })
}

fn watch(child: &Mutex<Option<Child>>, ceiling: Duration, report: &Path) -> WarmOutcome {
    let started = Instant::now();
    loop {
        {
            let mut slot = lock(child);
            let Some(running) = slot.as_mut() else {
                // Stopped by the owner: the session is ending.
                return WarmOutcome::Failed;
            };
            match running.try_wait() {
                // The exit status is not the verdict: the recorded reply
                // cannot satisfy the completion check, so a warm that compiled
                // everything still exits non-zero. The report decides.
                Ok(Some(_)) => {
                    slot.take();
                    return if turn_reached_wrap_up(report) {
                        WarmOutcome::Finished
                    } else {
                        WarmOutcome::Failed
                    };
                }
                Ok(None) if started.elapsed() >= ceiling => {
                    drop(slot);
                    stop_child(child);
                    return WarmOutcome::TimedOut;
                }
                Ok(None) => {}
                Err(_) => {
                    drop(slot);
                    stop_child(child);
                    return WarmOutcome::Failed;
                }
            }
        }
        std::thread::sleep(POLL_INTERVAL);
    }
}

fn stop_child(slot: &Mutex<Option<Child>>) {
    if let Some(mut child) = lock(slot).take() {
        // The child leads its own process group (`prepare_child`). Stop the
        // whole group, so nothing it started is left running under init.
        #[cfg(unix)]
        if let Ok(group) = i32::try_from(child.id()) {
            // SAFETY: a plain signal to a process group this host created.
            unsafe {
                libc::kill(-group, libc::SIGKILL);
            }
        }
        let _ = child.kill();
        let _ = child.wait();
    }
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// One stamp per binary, compiler and pipeline tree: an upgrade, a Harn repin
/// or a different pipeline root each compile different bytecode.
fn stamp_path(cache_dir: &Path, compiler_identity: &str, pipeline_root: &Path) -> PathBuf {
    // `DefaultHasher::new` uses fixed keys, so one binary always derives the
    // same name; the inputs already change whenever the binary does.
    let product = burin_tui_util::product_info::linked_harn();
    let mut hasher = DefaultHasher::new();
    for part in [
        burin_tui_util::product_info::version(),
        burin_tui_util::product_info::git_sha(),
        if burin_tui_util::product_info::is_dirty() {
            "dirty"
        } else {
            "clean"
        },
        product.revision,
        compiler_identity,
        &*pipeline_root.to_string_lossy(),
    ] {
        part.hash(&mut hasher);
    }
    cache_dir.join(format!(
        "burin-first-use-warm-{:016x}.stamp",
        hasher.finish()
    ))
}

fn warm_command(executable: &Path, scratch: &Path) -> std::io::Result<Command> {
    let project = scratch.join("project");
    let home = scratch.join("home");
    std::fs::create_dir_all(&project)?;
    std::fs::create_dir_all(&home)?;
    std::fs::write(project.join("README.md"), "Burin first-use warm.\n")?;
    std::fs::write(home.join("config.json"), WARM_CONFIG)?;
    let reply = scratch.join("reply.jsonl");
    std::fs::write(&reply, WARM_REPLY)?;
    let report = std::fs::File::create(scratch.join(REPORT_FILE))?;

    // Provider and account credentials are withheld like any child Burin does
    // not trust with them; `--llm-mock` replays every model call, so the turn
    // never needs a key or reaches a provider, and `--no-web` removes web
    // tools.
    let mut command = burin_tui_util::repo_command::repo_command(executable);
    command
        .arg("headless")
        .arg("--project")
        .arg(&project)
        .args(["--print-json", "agent", "--approve", "auto", "--no-web"])
        .arg("--llm-mock")
        .arg(&reply)
        .args(["--timeout", &WARM_CEILING.as_secs().to_string()])
        .args(["--task", "Reply once, then finish."])
        .current_dir(&project)
        .env("BURIN_HOME", &home)
        .env("BURIN_TUI_CONFIG_DIR", &home)
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("HARN_STATE_DIR", scratch.join("harn-state"))
        // The scratch project sits under the person's home. Stop Git there so
        // a home directory that is itself a repository is never inspected.
        .env("GIT_CEILING_DIRECTORIES", scratch)
        .stdin(Stdio::null())
        .stdout(Stdio::from(report))
        .stderr(Stdio::null());
    for name in WITHHELD_ENV {
        command.env_remove(name);
    }
    prepare_child(&mut command);
    Ok(command)
}

/// Yield the CPU to the interactive session whenever both want it, and on
/// Linux die with it even when it is killed without unwinding. Elsewhere a
/// child that loses its parent that way still ends at its own `--timeout`.
#[cfg(unix)]
fn prepare_child(command: &mut Command) {
    use std::os::unix::process::CommandExt;
    // Its own group, so stopping the warm also stops what the warm started,
    // and a terminal Ctrl+C reaches only the interactive session.
    command.process_group(0);
    // SAFETY: `nice` and `prctl` are single async-signal-safe system calls;
    // the closure allocates nothing and touches no shared state between fork
    // and exec.
    unsafe {
        command.pre_exec(|| {
            libc::nice(10);
            #[cfg(target_os = "linux")]
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
            Ok(())
        });
    }
}

#[cfg(not(unix))]
fn prepare_child(_command: &mut Command) {}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    /// A warm that never ends is stopped, leaves no stamp claiming the cache
    /// is warm, and leaves no scratch files behind.
    #[test]
    fn a_stuck_warm_is_stopped_at_the_ceiling_without_a_stamp() {
        let scratch = tempfile::tempdir().unwrap();
        let scratch_path = scratch.path().to_path_buf();
        let stamp = scratch_path.with_extension("stamp");
        let mut command = Command::new("/bin/sleep");
        command.arg("30");
        let started = Instant::now();
        let mut warm = FirstUseWarm::spawn(
            command,
            scratch,
            Duration::from_millis(300),
            Some(stamp.clone()),
        )
        .expect("spawn");
        assert_eq!(warm.finish_after_watcher(), WarmOutcome::TimedOut);
        assert!(started.elapsed() < Duration::from_secs(10));
        assert!(lock(&warm.child).is_none(), "child was stopped");
        assert!(!stamp.exists(), "a stopped warm leaves no stamp");
        assert!(!scratch_path.exists(), "scratch is removed");
    }

    /// A turn that got its model reply but died before wrap-up leaves the
    /// completion check and wrap-up modules uncompiled, so it writes no stamp.
    #[test]
    fn a_warm_that_exits_before_wrap_up_leaves_no_stamp() {
        for (report, expected) in [
            (r#"{"assistant_messages":["Ready."]}"#, WarmOutcome::Failed),
            (
                r#"{"assistant_messages":["Ready."],"completion_receipt":{"schema":"burin.completion_receipt.v1"}}"#,
                WarmOutcome::Finished,
            ),
        ] {
            let scratch = tempfile::tempdir().unwrap();
            let stamp = scratch.path().with_extension("stamp");
            let mut command = Command::new("/bin/sh");
            command
                .arg("-c")
                .arg(r#"printf '%s' "$2" > "$1/report.json""#)
                .arg("sh")
                .arg(scratch.path())
                .arg(report);
            let mut warm = FirstUseWarm::spawn(
                command,
                scratch,
                Duration::from_secs(10),
                Some(stamp.clone()),
            )
            .expect("spawn");
            assert_eq!(warm.finish_after_watcher(), expected);
            assert_eq!(stamp.exists(), expected == WarmOutcome::Finished);
            let _ = std::fs::remove_file(&stamp);
        }
    }

    /// Stopping the warm stops what it started too. Killing only the child
    /// left its own children running under init, which the terminal recovery
    /// gate refused as a descendant that changed ancestry.
    #[test]
    fn stopping_a_warm_leaves_none_of_its_descendants_running() {
        let scratch = tempfile::tempdir().unwrap();
        let pid_file = scratch.path().join("grandchild.pid");
        let mut command = Command::new("/bin/sh");
        command
            .arg("-c")
            .arg(r#"/bin/sleep 30 & echo $! > "$1"; wait"#)
            .arg("sh")
            .arg(&pid_file);
        prepare_child(&mut command);
        let warm = FirstUseWarm::spawn(
            command,
            tempfile::tempdir().unwrap(),
            Duration::from_secs(60),
            None,
        )
        .expect("spawn");
        let deadline = Instant::now() + Duration::from_secs(10);
        let grandchild: i32 = loop {
            if let Some(pid) = std::fs::read_to_string(&pid_file)
                .ok()
                .and_then(|text| text.trim().parse().ok())
            {
                break pid;
            }
            assert!(
                Instant::now() < deadline,
                "the warm never started its child"
            );
            std::thread::sleep(Duration::from_millis(20));
        };
        warm.stop();
        let deadline = Instant::now() + Duration::from_secs(5);
        // SAFETY: signal 0 only probes whether the pid still exists.
        while unsafe { libc::kill(grandchild, 0) } == 0 {
            assert!(
                Instant::now() < deadline,
                "the warm's child outlived the warm"
            );
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// The first turn stops a warm still running, so the two never compile
    /// side by side for the rest of that turn.
    #[test]
    fn the_first_turn_stops_a_running_warm() {
        let mut command = Command::new("/bin/sleep");
        command.arg("30");
        let warm = FirstUseWarm::spawn(
            command,
            tempfile::tempdir().unwrap(),
            Duration::from_secs(60),
            None,
        )
        .expect("spawn");
        let child = Arc::clone(&warm.child);
        let (transport, mut requests) = burin_tui_engine::ChannelTransport::for_test();
        let mut app = crate::core::App::new_with_project_root("/burin-test/nonexistent-worktree");
        app.session_id = Some("sess-1".into());
        app.first_use_warm = Some(warm);
        assert!(lock(&child).is_some(), "warm is running before the turn");

        app.submit_text(&transport, "summarize this repo")
            .expect("submit");

        let frame = requests.try_recv().expect("the prompt is sent");
        assert_eq!(frame["method"], "session/prompt");
        assert!(lock(&child).is_none(), "the first turn stopped the warm");
        assert!(app.first_use_warm.is_none());
    }

    /// Only stale `run-*` directories directly in the root are removed; a
    /// fresh one, another name, and a symlink (and what it points at) stay.
    #[test]
    fn the_sweep_removes_only_stale_owned_scratch_directories() {
        let root = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let owned = root.path().join("run-abc");
        let other = root.path().join("keep-me");
        let link = root.path().join("run-link");
        std::fs::create_dir_all(owned.join("project")).unwrap();
        std::fs::create_dir(&other).unwrap();
        std::fs::write(outside.path().join("precious"), "x").unwrap();
        std::os::unix::fs::symlink(outside.path(), &link).unwrap();

        sweep_stale_scratch(root.path(), SystemTime::now());
        assert!(owned.exists(), "a scratch directory still in use is kept");

        sweep_stale_scratch(root.path(), SystemTime::now() + 2 * STALE_SCRATCH_AFTER);
        assert!(!owned.exists(), "a stale scratch directory is removed");
        assert!(other.exists(), "a name Burin did not create is kept");
        assert!(link.symlink_metadata().is_ok(), "a symlink is not followed");
        assert!(outside.path().join("precious").exists());
    }

    impl FirstUseWarm {
        /// Wait for the watcher's own verdict rather than stopping the child.
        fn finish_after_watcher(&mut self) -> WarmOutcome {
            self.watcher.take().unwrap().join().unwrap()
        }
    }
}
