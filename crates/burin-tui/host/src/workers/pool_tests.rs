use std::process::Command;

use serde_json::json;

use super::*;

fn git_in(dir: &Path, args: &[&str]) {
    let status = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=f", "-c", "user.email=f@example.com"])
        .args(["-c", "commit.gpgsign=false"])
        .args(args)
        .status()
        .unwrap();
    assert!(status.success(), "git {args:?}");
}

fn pool(ceiling: f64, binary: &str, root: &Path) -> WorkerPool {
    WorkerPool::new(WorkersConfig {
        pool_ceiling_usd: Some(ceiling),
        root: Some(root.to_path_buf()),
        binary: Some(PathBuf::from(binary)),
        launch_hook: None,
    })
}

/// The coordinator's own spend and its one share of headroom come out of the
/// same ceiling its workers reserve from, so together they cannot exceed the
/// one limit and a requested cap cannot take the coordinator's headroom.
#[test]
fn a_worker_is_clamped_to_what_the_coordinator_left() {
    let root = tempfile::tempdir().unwrap();
    let pool = pool(1.0, "/nonexistent/burin", root.path());
    let (_, cap, _, clamped) = pool
        .reserve(&json!({"spend_cap_usd": 0.5}), 0.7, None)
        .unwrap();
    assert!((cap - 0.1).abs() < 1e-9, "{cap}");
    assert!(clamped);

    let refused = pool.reserve(&json!({}), 0.7, None);
    assert!(
        refused
            .as_ref()
            .is_err_and(|error| error.contains(POOL_BUDGET_EXHAUSTED)),
        "{refused:?}"
    );
}

/// A refused start stays in the list under its goal. The coordinator's ledger
/// is built from the list, so a goal that vanished on refusal would read as
/// nothing left to do and let the coordinator report the request finished.
#[test]
fn a_refused_start_is_listed_under_its_goal() {
    let repo = fixture_repo();
    let root = tempfile::tempdir().unwrap();
    let pool = pool(1.0, "/nonexistent/burin", root.path());
    let context = || StartContext {
        project_root: repo.path(),
        model: None,
        explicit_trust: Some(TrustLevel::Trusted),
        parent_spent_usd: 1.0,
        consented_folders: None,
    };
    let refused = pool.dispatch(
        "start",
        &json!({"goal": "csv-export", "task": "Add CSV export."}),
        context(),
    );
    assert!(
        refused
            .as_ref()
            .is_err_and(|error| error.contains(POOL_BUDGET_EXHAUSTED)),
        "{refused:?}"
    );
    let listed = pool.dispatch("list", &json!({}), context()).unwrap();
    let workers = listed["workers"].as_array().unwrap();
    assert_eq!(workers.len(), 1, "{listed}");
    assert_eq!(workers[0]["goal"], json!("csv-export"));
    assert_eq!(workers[0]["state"], json!("refused"));
    assert!(
        workers[0]["reason"]
            .as_str()
            .is_some_and(|reason| reason.contains(POOL_BUDGET_EXHAUSTED)),
        "{listed}"
    );
}

/// The goal is the ledger's identity, so it is kept whole. Two goals that
/// shared their first 120 characters once collapsed into one, and a single
/// passing worker then met both.
#[test]
fn goals_sharing_a_long_prefix_stay_distinct() {
    let repo = fixture_repo();
    let root = tempfile::tempdir().unwrap();
    let pool = pool(1.0, "/nonexistent/burin", root.path());
    let context = || StartContext {
        project_root: repo.path(),
        model: None,
        explicit_trust: Some(TrustLevel::Trusted),
        parent_spent_usd: 1.0,
        consented_folders: None,
    };
    let prefix = "x".repeat(130);
    let goals = [format!("{prefix} parser"), format!("{prefix} docs")];
    for goal in &goals {
        let refused = pool.dispatch("start", &json!({"goal": goal, "task": "Do it."}), context());
        assert!(refused.is_err(), "{refused:?}");
    }
    let listed = pool.dispatch("list", &json!({}), context()).unwrap();
    let listed_goals: Vec<&str> = listed["workers"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|worker| worker["goal"].as_str())
        .collect();
    assert_eq!(
        listed_goals,
        [goals[0].as_str(), goals[1].as_str()],
        "{listed}"
    );
}

/// A worker started without a cap reserves a share of the ceiling, so the
/// independent workers started beside it still fit. Taking all that remained
/// left a live coordinator's second worker with nothing to start on.
#[test]
fn uncapped_workers_share_the_ceiling() {
    let root = tempfile::tempdir().unwrap();
    let pool = pool(3.0, "/nonexistent/burin", root.path());
    let (_, first, _, _) = pool.reserve(&json!({}), 0.0, None).unwrap();
    let (_, second, _, _) = pool.reserve(&json!({}), 0.0, None).unwrap();
    assert!((first - 0.6).abs() < 1e-9, "{first}");
    assert!((second - 0.6).abs() < 1e-9, "{second}");
}

/// A checkout whose `origin` has a default branch to start workers from.
fn fixture_repo() -> tempfile::TempDir {
    let repo = tempfile::tempdir().unwrap();
    let dir = repo.path();
    git_in(dir, &["init", "--quiet", "--initial-branch=main"]);
    std::fs::write(dir.join("README.md"), "fixture\n").unwrap();
    git_in(dir, &["add", "README.md"]);
    git_in(dir, &["commit", "--quiet", "-m", "fixture"]);
    let origin = dir.join("origin.git");
    git_in(
        dir,
        &["clone", "--quiet", "--bare", ".", &origin.to_string_lossy()],
    );
    git_in(dir, &["remote", "add", "origin", &origin.to_string_lossy()]);
    git_in(dir, &["fetch", "--quiet", "origin"]);
    git_in(dir, &["remote", "set-head", "origin", "main"]);
    burin_tui_util::workspace_trust::declare_trusted_for_run(&dir.to_string_lossy());
    repo
}

/// A start that fails after its worktree exists removes the worktree and its
/// branch, so the same id can be retried.
#[test]
fn a_failed_start_leaves_no_worktree_or_branch_behind() {
    let repo = fixture_repo();
    let dir = repo.path();
    let root = tempfile::tempdir().unwrap();
    let pool = pool(1.0, "/nonexistent/burin", root.path());
    let start = |pool: &WorkerPool| {
        pool.dispatch(
            "start",
            &json!({"id": "retry", "task": "anything"}),
            StartContext {
                project_root: dir,
                model: None,
                explicit_trust: Some(TrustLevel::Trusted),
                parent_spent_usd: 0.0,
                consented_folders: None,
            },
        )
    };
    for attempt in 0..2 {
        let failed = start(&pool);
        assert!(
            failed
                .as_ref()
                .is_err_and(|error| error.contains("launch worker")),
            "attempt {attempt}: {failed:?}"
        );
    }
    let repo_name = dir.file_name().unwrap();
    assert!(!root.path().join(repo_name).join("retry").exists());
    let branches = git(dir, &["branch", "--list", "burin-worker/*"]).unwrap();
    assert!(branches.is_empty(), "orphan branch: {branches}");
    assert_eq!(
        pool.inner.state.lock().unwrap().reserved_usd,
        0.0,
        "a failed start returns its reservation"
    );
}

fn repo_with_origin(dir: &Path) {
    std::fs::create_dir_all(dir).unwrap();
    git_in(dir, &["init", "--quiet", "--initial-branch=main"]);
    std::fs::write(dir.join("README.md"), "fixture\n").unwrap();
    git_in(dir, &["add", "README.md"]);
    git_in(dir, &["commit", "--quiet", "-m", "fixture"]);
    let origin = dir.with_extension("origin.git");
    git_in(
        dir,
        &["clone", "--quiet", "--bare", ".", &origin.to_string_lossy()],
    );
    git_in(dir, &["remote", "add", "origin", &origin.to_string_lossy()]);
    git_in(dir, &["fetch", "--quiet", "origin"]);
    git_in(dir, &["remote", "set-head", "origin", "main"]);
}

/// The assistant starts a worker only in a repository inside a folder the
/// person consented to. Anything else is refused before a cent is reserved
/// or a worktree exists, and the refusal names what the person can say.
#[test]
fn an_assistant_worker_outside_the_consented_folders_is_refused_before_anything_runs() {
    let temp = tempfile::tempdir().unwrap();
    let base = std::fs::canonicalize(temp.path()).unwrap();
    let env = burin_tui_util::test_env::EnvGuard::new(&["BURIN_HOME"]);
    env.set("BURIN_HOME", base.join("burin-home"));
    let allowed = base.join("allowed");
    let outside = base.join("outside");
    let monorepo = base.join("mono");
    repo_with_origin(&allowed);
    repo_with_origin(&outside);
    repo_with_origin(&monorepo);
    std::fs::create_dir_all(monorepo.join("sub")).unwrap();
    let private = base.join("private");
    std::fs::create_dir_all(&private).unwrap();

    let root = tempfile::tempdir().unwrap();
    let pool = pool(1.0, "/nonexistent/burin", root.path());
    let start = |folder: Option<&Path>, consented: Vec<PathBuf>| {
        let mut args = json!({"task": "anything"});
        if let Some(folder) = folder {
            args["folder"] = json!(folder.to_string_lossy());
        }
        pool.dispatch(
            "start",
            &args,
            StartContext {
                project_root: &private,
                model: None,
                explicit_trust: None,
                parent_spent_usd: 0.0,
                consented_folders: Some(consented),
            },
        )
    };
    let refused = start(Some(&outside), vec![allowed.clone()]).unwrap_err();
    assert!(refused.contains("not one of the folders"), "{refused}");
    assert!(refused.contains("add "), "{refused}");
    let refused = start(Some(&outside), Vec::new()).unwrap_err();
    assert!(refused.contains("no folders are allowed yet"), "{refused}");
    let refused = start(None, vec![allowed.clone()]).unwrap_err();
    assert!(refused.contains("not one of the folders"), "{refused}");
    let refused = start(Some(&monorepo.join("sub")), vec![monorepo.join("sub")]).unwrap_err();
    assert!(refused.contains("larger than the folder"), "{refused}");
    assert_eq!(pool.inner.state.lock().unwrap().reserved_usd, 0.0);
    assert!(std::fs::read_dir(root.path()).unwrap().next().is_none());

    // Positive control: the same start inside the consented folder passes
    // admission and reaches the launch, which fails only on the fake binary
    // or on the fixture's untrusted ledger.
    let admitted = start(Some(&allowed), vec![allowed.clone()]).unwrap_err();
    assert!(
        !admitted.contains("not one of the folders") && !admitted.contains("larger than"),
        "{admitted}"
    );
}

/// A run that reads its workspace as data must not start a worker that
/// writes, even in a repository the trust ledger already trusts.
#[test]
fn a_workspace_as_data_parent_starts_no_writing_worker() {
    let refused = worker_trust(
        Path::new("/tmp/any-worktree"),
        Path::new("/tmp/any-repo"),
        Some(TrustLevel::Untrusted),
    );
    assert!(
        refused
            .as_ref()
            .is_err_and(|error| error.contains("as data")),
        "{refused:?}"
    );
}

/// A reservation is spend in flight: it debits the coordinator's own ceiling,
/// so the coordinator and every worker together stay under the one limit,
/// however many workers reserve at once.
#[test]
fn concurrent_reservations_and_the_coordinator_never_exceed_the_ceiling() {
    let root = tempfile::tempdir().unwrap();
    let pool = Arc::new(pool(1.0, "/nonexistent/burin", root.path()));
    assert_eq!(pool.coordinator_ceiling_usd(), Some(1.0));
    let parent_spent = 0.1;
    let caps: Vec<f64> = (0..8)
        .map(|_| {
            let pool = Arc::clone(&pool);
            std::thread::spawn(move || {
                pool.reserve(&json!({"spend_cap_usd": 0.3}), parent_spent, None)
                    .map(|(_, cap, _, _)| cap)
            })
        })
        .collect::<Vec<_>>()
        .into_iter()
        .filter_map(|handle| handle.join().unwrap().ok())
        .collect();
    // The coordinator keeps a fifth of the ceiling above its spend. Two get
    // their 0.3, a third is clamped to the 0.1 left, and the rest are refused.
    assert_eq!(caps.len(), 3, "{caps:?}");
    let reserved: f64 = caps.iter().sum();
    assert!((reserved - 0.7).abs() < 1e-9, "{caps:?}");
    let coordinator = pool.coordinator_ceiling_usd().unwrap();
    assert!(
        (coordinator - parent_spent - 0.2).abs() < 1e-9,
        "{coordinator}"
    );
    assert!(reserved + coordinator <= 1.0 + 1e-9);

    // Uncapped starts get a full fifth or nothing: three get 0.2, and the
    // 0.1 left is refused rather than handed to an underfunded worker.
    let root = tempfile::tempdir().unwrap();
    let uncapped = Arc::new(self::pool(1.0, "/nonexistent/burin", root.path()));
    let results: Vec<Result<f64, String>> = (0..8)
        .map(|_| {
            let pool = Arc::clone(&uncapped);
            std::thread::spawn(move || {
                pool.reserve(&json!({}), parent_spent, None)
                    .map(|(_, cap, _, _)| cap)
            })
        })
        .collect::<Vec<_>>()
        .into_iter()
        .map(|handle| handle.join().unwrap())
        .collect();
    let caps: Vec<f64> = results.iter().filter_map(|r| r.clone().ok()).collect();
    assert_eq!(caps.len(), 3, "{results:?}");
    assert!(caps.iter().all(|cap| (cap - 0.2).abs() < 1e-9), "{caps:?}");
    assert!(
        results
            .iter()
            .filter_map(|r| r.as_ref().err())
            .all(|error| error.starts_with(POOL_BUDGET_EXHAUSTED)),
        "{results:?}"
    );
}

/// An uncapped start is refused, not clamped, while workers that could free
/// a full share are still running: at a $10 ceiling a coordinator that has
/// spent $1 with three running would otherwise start the fourth on $1. With
/// none running nothing comes back, so a late start takes what is left
/// rather than wait forever, unless that is under the minimum.
#[test]
fn an_uncapped_start_waits_for_a_full_share_only_while_workers_run() {
    let root = tempfile::tempdir().unwrap();
    let busy = pool(10.0, "/nonexistent/burin", root.path());
    for _ in 0..3 {
        let (_, cap, _, _) = busy.reserve(&json!({}), 1.0, None).unwrap();
        assert!((cap - 2.0).abs() < 1e-9, "{cap}");
    }
    let refused = busy.reserve(&json!({}), 1.0, None).unwrap_err();
    assert!(
        refused.starts_with("pool_budget_exhausted: 3 running, $6.00 reserved"),
        "{refused}"
    );

    let idle = pool(10.0, "/nonexistent/burin", root.path());
    let (_, cap, _, clamped) = idle.reserve(&json!({}), 6.5, None).unwrap();
    assert!((cap - 1.5).abs() < 1e-9, "{cap}");
    assert!(!clamped);
    let idle = pool(10.0, "/nonexistent/burin", root.path());
    let scrap = idle.reserve(&json!({}), 7.97, None).unwrap_err();
    assert!(
        scrap.starts_with("pool_budget_exhausted: 0 running"),
        "{scrap}"
    );
}

/// A stand-in worker binary that reports a $0.05 spend, then runs `tail`.
#[cfg(unix)]
fn fake_worker(dir: &Path, name: &str, tail: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;

    let path = dir.join(name);
    std::fs::write(
        &path,
        format!("#!/bin/sh\necho '{{\"usage\":{{\"total_cost_usd\":0.05}}}}'\n{tail}"),
    )
    .unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

/// A stand-in for a running worker's control socket: answers its live
/// status with `spent`, accepts `session/set_budget`, and records each
/// ceiling it was armed with. Anything else is refused, so a stop falls back
/// to killing the fake.
#[cfg(unix)]
fn serve_control(socket: &Path, spent: f64) -> Arc<Mutex<Vec<f64>>> {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixListener;

    let armed = Arc::new(Mutex::new(Vec::new()));
    let listener = UnixListener::bind(socket).unwrap();
    let record = Arc::clone(&armed);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { return };
            let mut line = String::new();
            if BufReader::new(&stream).read_line(&mut line).is_err() {
                continue;
            }
            let request: Value = serde_json::from_str(&line).unwrap_or_default();
            let reply = match request["method"].as_str() {
                Some("session/list") => json!({"jsonrpc": "2.0", "id": request["id"], "result": {
                    "state": "running", "sessionId": "s", "spend": {"knownCostUsd": spent}}}),
                Some("session/set_budget") => {
                    let usd = request["params"]["llm_cost_usd"].as_f64().unwrap();
                    record.lock().unwrap().push(usd);
                    json!({"jsonrpc": "2.0", "id": request["id"], "result": {"delivery": "accepted"}})
                }
                _ => json!({"jsonrpc": "2.0", "id": request["id"],
                            "error": {"code": -32601, "message": "not served"}}),
            };
            let _ = writeln!(stream, "{reply}");
        }
    });
    armed
}

/// The pass-5 wall-time path: five planned workers on a $10 ceiling, and the
/// fifth was refused until another finished, so two ran in series. Now the
/// fifth starts at once: the four running workers' unspent budget is re-divided
/// equally with it, each lowered over its control socket before the fifth
/// takes the difference, the coordinator keeps its floor, and the caps never
/// sum past the ceiling. A refund then goes back to the workers that made room.
/// Negative control: when an equal split would leave a newcomer less than a
/// quarter share, nothing is lowered and the start is refused by name.
#[cfg(unix)]
#[test]
fn five_planned_workers_all_start_under_a_ten_dollar_ceiling() {
    let repo = fixture_repo();
    let scripts = tempfile::tempdir().unwrap();
    let parked = fake_worker(scripts.path(), "parked", "exec sleep 60\n");
    let root = tempfile::tempdir().unwrap();
    let pool = pool(10.0, parked.to_str().unwrap(), root.path());
    let start = |pool: &WorkerPool, id: &str| {
        pool.dispatch(
            "start",
            &json!({"id": id, "goal": id, "task": "anything"}),
            StartContext {
                project_root: repo.path(),
                model: None,
                explicit_trust: Some(TrustLevel::Trusted),
                parent_spent_usd: 0.0,
                consented_folders: None,
            },
        )
    };
    let caps = |pool: &WorkerPool| -> Vec<(String, f64)> {
        let state = pool.inner.state.lock().unwrap();
        state
            .workers
            .values()
            .map(|worker| (worker.id.clone(), worker.cap_usd()))
            .collect()
    };
    let within_ceiling = |pool: &WorkerPool| {
        let reserved = pool.inner.state.lock().unwrap().reserved_usd;
        let counted: f64 = caps(pool).iter().map(|(_, cap)| cap).sum();
        assert!(reserved <= counted + 1e-9, "{reserved} > {counted}");
        assert!(
            reserved + 2.0 <= 10.0 + 1e-9,
            "the coordinator's floor: {reserved}"
        );
    };

    let mut armed = Vec::new();
    for id in ["w1", "w2", "w3", "w4"] {
        let started = start(&pool, id).unwrap();
        assert!(
            (started["spend_cap_usd"].as_f64().unwrap() - 2.0).abs() < 1e-9,
            "{started}"
        );
        armed.push(serve_control(&pool.worker(id).unwrap().socket, 0.2));
    }
    // Each running worker has $1.80 unspent; split five ways, $1.44 each.
    let fifth = start(&pool, "w5").unwrap();
    assert!(
        (fifth["spend_cap_usd"].as_f64().unwrap() - 1.44).abs() < 1e-9,
        "{fifth}"
    );
    for record in &armed {
        assert_eq!(record.lock().unwrap().len(), 1);
        assert!((record.lock().unwrap()[0] - 1.64).abs() < 1e-9);
    }
    let running = pool
        .snapshot(None)
        .unwrap()
        .iter()
        .filter(|worker| worker["state"] == json!("running"))
        .count();
    assert_eq!(running, 5, "every planned worker runs at once");
    within_ceiling(&pool);
    assert!(pool.coordinator_ceiling_usd().unwrap() >= 2.0 - 1e-9);

    // w5's fake writes $0.05 of spend; stopped, it returns $1.39 to the four
    // that made room, a quarter each, up to the $2.00 they started with.
    let result_path = pool.worker("w5").unwrap().result_path.clone();
    let deadline = Instant::now() + Duration::from_secs(20);
    while std::fs::read_to_string(&result_path)
        .unwrap_or_default()
        .is_empty()
    {
        assert!(Instant::now() < deadline, "w5 never reported");
        std::thread::sleep(Duration::from_millis(20));
    }
    pool.stop(Some("w5")).unwrap();
    let deadline = Instant::now() + Duration::from_secs(20);
    while armed.iter().any(|record| record.lock().unwrap().len() < 2) {
        assert!(
            Instant::now() < deadline,
            "the refund never reached the workers"
        );
        std::thread::sleep(Duration::from_millis(20));
    }
    for record in &armed {
        let raised = record.lock().unwrap()[1];
        assert!((raised - (1.64 + 1.39 / 4.0)).abs() < 1e-9, "{raised}");
    }
    within_ceiling(&pool);

    // Negative control: four workers that have spent $1.70 of $2.00 leave
    // $0.24 each for a fifth, under a quarter share. Nothing is lowered.
    let root = tempfile::tempdir().unwrap();
    let spent = self::pool(10.0, parked.to_str().unwrap(), root.path());
    let mut untouched = Vec::new();
    for id in ["s1", "s2", "s3", "s4"] {
        start(&spent, id).unwrap();
        untouched.push(serve_control(&spent.worker(id).unwrap().socket, 1.7));
    }
    let refused = start(&spent, "s5").unwrap_err();
    assert!(refused.starts_with(POOL_BUDGET_EXHAUSTED), "{refused}");
    assert!(untouched
        .iter()
        .all(|record| record.lock().unwrap().is_empty()));
    within_ceiling(&spent);
}

/// A coordinator that ends while its workers run (its own budget spent, or
/// its process exiting) drops the pool. Each worker must still get a
/// `stopped` result in the events log a reader keeps; the watcher threads
/// that would otherwise record it die with the process.
#[cfg(unix)]
fn assert_ending_the_pool_records_each_worker_stopped(
    end: impl FnOnce(WorkerPool) -> Option<WorkerPool>,
) {
    let repo = fixture_repo();
    let scripts = tempfile::tempdir().unwrap();
    let parked = fake_worker(scripts.path(), "parked", "exec sleep 60\n");
    let root = tempfile::tempdir().unwrap();
    let pool = pool(10.0, parked.to_str().unwrap(), root.path());
    let mut events = Vec::new();
    for id in ["a", "b"] {
        let started = pool
            .dispatch(
                "start",
                &json!({"id": id, "task": "anything"}),
                StartContext {
                    project_root: repo.path(),
                    model: None,
                    explicit_trust: Some(TrustLevel::Trusted),
                    parent_spent_usd: 0.0,
                    consented_folders: None,
                },
            )
            .unwrap();
        events.push(PathBuf::from(started["events_path"].as_str().unwrap()));
    }
    // Read the events before anything else can drop the pool, so a stop that
    // left the recording to the drop fails here.
    let kept = end(pool);
    events.dedup();
    let finished: Vec<Value> = events
        .iter()
        .flat_map(|path| {
            std::fs::read_to_string(path)
                .unwrap_or_default()
                .lines()
                .map(str::to_string)
                .collect::<Vec<_>>()
        })
        .filter_map(|line| serde_json::from_str::<Value>(&line).ok())
        .filter(|event| event["event"] == json!("finished"))
        .collect();
    for id in ["a", "b"] {
        let event = finished
            .iter()
            .find(|event| event["id"] == json!(id))
            .unwrap_or_else(|| panic!("worker {id} has no finished event: {finished:?}"));
        assert_eq!(event["status"], json!("stopped"), "{event}");
    }
    drop(kept);
}

#[cfg(unix)]
#[test]
fn dropping_the_pool_records_every_running_worker_as_stopped() {
    assert_ending_the_pool_records_each_worker_stopped(|pool| {
        drop(pool);
        None
    });
}

/// The owning run stops the whole pool when its own stop is accepted or its
/// turn ends; that stop records each worker itself.
#[cfg(unix)]
#[test]
fn stopping_the_pool_records_every_running_worker_as_stopped() {
    assert_ending_the_pool_records_each_worker_stopped(|pool| {
        pool.stop(None).unwrap();
        Some(pool)
    });
}

/// Once the coordinator has spent anything, a fifth of the ceiling above its
/// spend leaves room for only three uncapped workers at once; the fourth
/// waits for a finish rather than starting short.
#[test]
fn a_coordinator_that_has_spent_runs_three_uncapped_workers_at_once() {
    let root = tempfile::tempdir().unwrap();
    let pool = pool(10.0, "/nonexistent/burin", root.path());
    for _ in 0..3 {
        let (_, cap, _, _) = pool.reserve(&json!({}), 0.1, None).unwrap();
        assert!((cap - 2.0).abs() < 1e-9, "{cap}");
    }
    let refused = pool.reserve(&json!({}), 0.1, None).unwrap_err();
    assert!(
        refused.starts_with("pool_budget_exhausted: 3 running, $6.00 reserved"),
        "{refused}"
    );
}

/// A start whose launch fails is no longer counted as starting, so the next
/// uncapped start with nothing running takes what is left instead of waiting
/// on a worker that will never finish.
#[test]
fn a_failed_launch_frees_its_starting_slot() {
    let repo = fixture_repo();
    let root = tempfile::tempdir().unwrap();
    let pool = pool(10.0, "/nonexistent/burin", root.path());
    let context = || StartContext {
        project_root: repo.path(),
        model: None,
        explicit_trust: Some(TrustLevel::Trusted),
        parent_spent_usd: 6.5,
        consented_folders: None,
    };
    // Reserved, then failed in the launch itself: a refusal before `reserve`
    // would prove nothing about the slot.
    let failed = pool.dispatch("start", &json!({"task": "anything"}), context());
    assert!(
        failed
            .as_ref()
            .is_err_and(|error| error.contains("launch worker")),
        "{failed:?}"
    );
    let state = pool.inner.state.lock().unwrap();
    assert_eq!(state.starting, 0);
    assert!(state.reserved_usd.abs() < 1e-9, "{}", state.reserved_usd);
    drop(state);
    let (_, cap, _, _) = pool.reserve(&json!({}), 6.5, None).unwrap();
    assert!((cap - 1.5).abs() < 1e-9, "{cap}");
}

/// A worker that finishes under its cap returns the rest to the coordinator;
/// one stopped mid-run keeps only what it reported spending.
#[cfg(unix)]
#[test]
fn a_finished_or_stopped_worker_returns_its_unspent_reservation() {
    use std::os::unix::fs::PermissionsExt;

    let repo = fixture_repo();
    let dir = repo.path();
    let scripts = tempfile::tempdir().unwrap();
    let fake = |name: &str, tail: &str| {
        let path = scripts.path().join(name);
        std::fs::write(
            &path,
            format!("#!/bin/sh\necho '{{\"usage\":{{\"total_cost_usd\":0.05}}}}'\n{tail}"),
        )
        .unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path
    };
    let quick = fake("quick", "");
    let parked = fake("parked", "exec sleep 60\n");
    let root = tempfile::tempdir().unwrap();
    let start = |binary: &Path, id: &str| {
        let pool = WorkerPool::new(WorkersConfig {
            pool_ceiling_usd: Some(1.0),
            root: Some(root.path().to_path_buf()),
            binary: Some(binary.to_path_buf()),
            launch_hook: None,
        });
        pool.dispatch(
            "start",
            &json!({"id": id, "task": "anything", "spend_cap_usd": 0.4}),
            StartContext {
                project_root: dir,
                model: None,
                explicit_trust: Some(TrustLevel::Trusted),
                parent_spent_usd: 0.0,
                consented_folders: None,
            },
        )
        .unwrap();
        pool
    };
    let finished = |pool: &WorkerPool, id: &str| {
        let deadline = Instant::now() + Duration::from_secs(20);
        while pool.snapshot(Some(id)).unwrap()[0]["state"] != json!("finished") {
            assert!(Instant::now() < deadline, "worker {id} never finished");
            std::thread::sleep(Duration::from_millis(50));
        }
    };

    let early = start(&quick, "early");
    finished(&early, "early");
    let ceiling = early.coordinator_ceiling_usd().unwrap();
    assert!((ceiling - 0.95).abs() < 1e-9, "{ceiling}");

    let stopped = start(&parked, "stopped");
    let ceiling = stopped.coordinator_ceiling_usd().unwrap();
    assert!(
        (ceiling - 0.6).abs() < 1e-9,
        "a running worker holds its cap: {ceiling}"
    );
    // Stop it only once it has reported its spend; one killed before that
    // keeps its whole reservation, because its spend is unknown.
    let result_path = PathBuf::from(
        stopped.snapshot(Some("stopped")).unwrap()[0]["result_path"]
            .as_str()
            .unwrap(),
    );
    let deadline = Instant::now() + Duration::from_secs(20);
    while std::fs::read_to_string(&result_path)
        .unwrap_or_default()
        .is_empty()
    {
        assert!(Instant::now() < deadline, "the worker never reported");
        std::thread::sleep(Duration::from_millis(20));
    }
    stopped.stop(None).unwrap();
    finished(&stopped, "stopped");
    let ceiling = stopped.coordinator_ceiling_usd().unwrap();
    assert!((ceiling - 0.95).abs() < 1e-9, "{ceiling}");
}

/// The coordinator's declared verifier may be a secret eval oracle. A worker
/// inherits the rest of the coordinator's environment but never that variable,
/// so the worker's headless run cannot take it up as its own verifier.
#[cfg(unix)]
#[test]
fn a_worker_never_inherits_the_coordinators_declared_verifier() {
    use std::os::unix::fs::PermissionsExt;

    let env =
        burin_tui_util::test_env::EnvGuard::new(&[WORKER_WITHHELD_ENV, "BURIN_WORKER_ENV_CONTROL"]);
    env.set(WORKER_WITHHELD_ENV, "python -m pytest -q tests/hidden");
    env.set("BURIN_WORKER_ENV_CONTROL", "inherited");
    let repo = fixture_repo();
    let scripts = tempfile::tempdir().unwrap();
    let binary = scripts.path().join("print-env");
    std::fs::write(&binary, "#!/bin/sh\nenv\n").unwrap();
    std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o755)).unwrap();
    let root = tempfile::tempdir().unwrap();
    let pool = pool(1.0, &binary.to_string_lossy(), root.path());
    pool.dispatch(
        "start",
        &json!({"id": "env", "task": "anything", "spend_cap_usd": 0.4}),
        StartContext {
            project_root: repo.path(),
            model: None,
            explicit_trust: Some(TrustLevel::Trusted),
            parent_spent_usd: 0.0,
            consented_folders: None,
        },
    )
    .unwrap();
    let deadline = Instant::now() + Duration::from_secs(20);
    while pool.snapshot(Some("env")).unwrap()[0]["state"] != json!("finished") {
        assert!(Instant::now() < deadline, "the worker never finished");
        std::thread::sleep(Duration::from_millis(50));
    }
    let result_path = PathBuf::from(
        pool.snapshot(Some("env")).unwrap()[0]["result_path"]
            .as_str()
            .unwrap(),
    );
    let printed = std::fs::read_to_string(result_path).unwrap();
    assert!(
        printed.contains("BURIN_WORKER_ENV_CONTROL=inherited"),
        "{printed}"
    );
    assert!(
        !printed.contains(&format!("{WORKER_WITHHELD_ENV}=")),
        "{printed}"
    );
}

/// A pool with no ceiling refuses every start and asks for no re-arm.
#[test]
fn a_pool_with_no_ceiling_refuses_workers() {
    let pool = WorkerPool::new(WorkersConfig::default());
    assert_eq!(pool.coordinator_ceiling_usd(), None);
    let refused = pool.reserve(&json!({"spend_cap_usd": 0.1}), 0.0, None);
    assert!(
        refused
            .as_ref()
            .is_err_and(|error| error.contains("no spend ceiling")),
        "{refused:?}"
    );
}

/// A worker that finished, ran a passing check, and says it landed work: the
/// claim every case below shares, so only the branch decides the result.
#[cfg(unix)]
fn claiming_worker(dir: &Path, name: &str, tail: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;

    let envelope = json!({
        "end_reason": "completed",
        "terminal": {"kind": "natural"},
        "work_landed": true,
        "usage": {"total_cost_usd": 0.05},
        "tool_call_events": [{
            "tool_name": "run",
            "status": "completed",
            "raw_output": {"data": {"run_outcome": {
                "command": "make check", "intent": "test",
                "exit_code": 0, "command_status": "succeeded",
            }}, "text": "ok"},
        }],
    });
    let path = dir.join(name);
    std::fs::write(
        &path,
        format!("#!/bin/sh\nset -e\n{tail}echo '{envelope}'\n"),
    )
    .unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

/// The sqlglot backlog defect path: workers followed the project's
/// contributor guide, committed on a branch they named themselves, read as
/// done, and their `burin-worker/<id>` branches merged empty. The pool reads
/// the worktree's HEAD at finish, keeps commits that build on the worker
/// branch, and never lets a claim stand for a branch with nothing on it.
#[cfg(unix)]
#[test]
fn a_finished_worker_s_commits_land_on_its_branch_or_read_as_not_landed() {
    let repo = fixture_repo();
    let dir = repo.path();
    let scripts = tempfile::tempdir().unwrap();
    let commit =
        "git -c user.name=f -c user.email=f@example.com -c commit.gpgsign=false commit -q -m fix\n";
    let edit = "echo fix > fix.txt\ngit add fix.txt\n";
    let root = tempfile::tempdir().unwrap();
    let run = |id: &str, tail: &str| -> Value {
        let binary = claiming_worker(scripts.path(), id, tail);
        let pool = pool(1.0, &binary.to_string_lossy(), root.path());
        pool.dispatch(
            "start",
            &json!({"id": id, "task": "anything", "spend_cap_usd": 0.4}),
            StartContext {
                project_root: dir,
                model: None,
                explicit_trust: Some(TrustLevel::Trusted),
                parent_spent_usd: 0.0,
                consented_folders: None,
            },
        )
        .unwrap();
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let snapshot = pool.snapshot(Some(id)).unwrap()[0].clone();
            if snapshot["state"] == json!("finished") {
                return snapshot;
            }
            assert!(Instant::now() < deadline, "worker {id} never finished");
            std::thread::sleep(Duration::from_millis(50));
        }
    };
    let base = git(dir, &["rev-parse", "main"]).unwrap();
    // What a merge of the worker branch into the start commit brings.
    let merged = |id: &str| -> Result<String, String> {
        git(dir, &["checkout", "-q", "--detach", &base]).unwrap();
        git(
            dir,
            &["merge", "-q", "--no-edit", &format!("burin-worker/{id}")],
        )
        .unwrap();
        let file = std::fs::read_to_string(dir.join("fix.txt")).map_err(|e| e.to_string());
        git(dir, &["checkout", "-q", "main"]).unwrap();
        file
    };

    // (a) A self-named branch: the worker branch moves to it and the merge
    // carries the fix.
    let named = run(
        "named",
        &format!("git checkout -q -b fix-own-name\n{edit}{commit}"),
    );
    assert_eq!(named["result"]["status"], json!("done"), "{named}");
    assert_eq!(
        named["result"]["committed_on"],
        json!("fix-own-name"),
        "{named}"
    );
    assert_eq!(merged("named").as_deref(), Ok("fix\n"), "{named}");

    // (b) A detached HEAD: same, and the result names the commit.
    let detached = run(
        "detached",
        &format!("git checkout -q --detach\n{edit}{commit}"),
    );
    let head = detached["result"]["committed_on"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    assert_eq!(head.len(), 40, "committed_on is the commit: {detached}");
    assert_eq!(detached["result"]["status"], json!("done"), "{detached}");
    assert_eq!(merged("detached").as_deref(), Ok("fix\n"), "{detached}");

    // (c) HEAD on a commit unrelated to the start: stranded, never done, and
    // the worker branch untouched.
    let unrelated = run(
        "unrelated",
        &format!("git checkout -q --orphan elsewhere\n{edit}{commit}"),
    );
    assert_eq!(
        unrelated["result"]["status"],
        json!("failed"),
        "{unrelated}"
    );
    assert_eq!(
        unrelated["result"]["reason"],
        json!("work_stranded"),
        "{unrelated}"
    );
    assert_eq!(
        unrelated["result"]["work_stranded"]["reason"],
        json!("HEAD does not descend from the start commit"),
        "{unrelated}"
    );
    assert!(
        unrelated["result"].get("committed_on").is_none(),
        "{unrelated}"
    );
    assert_eq!(
        git(dir, &["rev-parse", "burin-worker/unrelated"]),
        Ok(base.clone())
    );

    // (d) Edits never committed: nothing on the branch, so not landed.
    let uncommitted = run("uncommitted", edit);
    assert_eq!(
        uncommitted["result"]["reason"],
        json!("nothing_landed"),
        "{uncommitted}"
    );
    assert_eq!(
        uncommitted["result"]["diff"]["uncommitted"],
        json!(1),
        "{uncommitted}"
    );

    // A worker that commits on its worker branch needs no move.
    let stayed = run("stayed", &format!("{edit}{commit}"));
    assert_eq!(stayed["result"]["status"], json!("done"), "{stayed}");
    assert!(stayed["result"].get("committed_on").is_none(), "{stayed}");
    assert_eq!(merged("stayed").as_deref(), Ok("fix\n"), "{stayed}");
}

/// The pair-35 defect path: two workers append tests to the same file, the
/// second branch conflicts at merge, and the coordinator reported every item
/// done with nothing merged. Merging now lands the first branch, names the
/// conflicting file for the second without touching the tree, and a worker
/// re-queued after the merge starts from the checked-out commit, which holds
/// the first item, so it lands on top. The conflicting worker, started from
/// the commit before the merge, is the negative control.
#[cfg(unix)]
#[test]
fn conflicting_worker_branches_merge_in_order_and_a_requeued_worker_lands_on_the_merged_tree() {
    let repo = fixture_repo();
    let dir = repo.path();
    std::fs::create_dir_all(dir.join("tests")).unwrap();
    std::fs::write(dir.join("tests/test_databricks.py"), "base\n").unwrap();
    git_in(dir, &["add", "tests"]);
    git_in(dir, &["commit", "--quiet", "-m", "tests"]);
    git_in(dir, &["push", "--quiet", "origin", "main"]);
    git_in(dir, &["fetch", "--quiet", "origin"]);
    // The merge commits in the project checkout carry the project's identity.
    git_in(dir, &["config", "user.name", "f"]);
    git_in(dir, &["config", "user.email", "f@example.com"]);
    git_in(dir, &["config", "commit.gpgsign", "false"]);
    // Every worker appends its own id's item to the same test file.
    let scripts = tempfile::tempdir().unwrap();
    let binary = claiming_worker(
        scripts.path(),
        "append",
        "item=$(basename \"$PWD\" | cut -d- -f1)\necho \"$item\" >> tests/test_databricks.py\n\
         git -c user.name=f -c user.email=f@example.com -c commit.gpgsign=false commit -q -am \"$item\"\n",
    );
    let root = tempfile::tempdir().unwrap();
    let pool = pool(5.0, &binary.to_string_lossy(), root.path());
    let start = |id: &str| {
        pool.dispatch(
            "start",
            &json!({"id": id, "goal": id, "task": "append", "spend_cap_usd": 0.3}),
            StartContext {
                project_root: dir,
                model: None,
                explicit_trust: Some(TrustLevel::Trusted),
                parent_spent_usd: 0.0,
                consented_folders: None,
            },
        )
        .unwrap();
        let deadline = Instant::now() + Duration::from_secs(20);
        while pool.snapshot(Some(id)).unwrap()[0]["state"] != json!("finished") {
            assert!(Instant::now() < deadline, "worker {id} never finished");
            std::thread::sleep(Duration::from_millis(50));
        }
    };
    let ids = |list: &Value| -> Vec<String> {
        list.as_array()
            .unwrap()
            .iter()
            .map(|entry| entry["id"].as_str().unwrap().to_string())
            .collect()
    };
    let file = || std::fs::read_to_string(dir.join("tests/test_databricks.py")).unwrap();

    start("spark-w1");
    start("databricks-w2");
    let merge = pool
        .dispatch(
            "merge",
            &json!({}),
            StartContext {
                project_root: dir,
                model: None,
                explicit_trust: Some(TrustLevel::Trusted),
                parent_spent_usd: 0.0,
                consented_folders: None,
            },
        )
        .unwrap();
    assert_eq!(ids(&merge["merged"]), ["spark-w1"], "{merge}");
    assert_eq!(ids(&merge["conflicted"]), ["databricks-w2"], "{merge}");
    assert_eq!(
        merge["conflicted"][0]["files"],
        json!(["tests/test_databricks.py"]),
        "{merge}"
    );
    assert_eq!(
        file(),
        "base\nspark\n",
        "a conflict leaves the merged tree as it was"
    );
    assert!(git(dir, &["status", "--porcelain", "--untracked-files=no"])
        .unwrap()
        .is_empty());
    let listed = pool
        .dispatch(
            "list",
            &json!({}),
            StartContext {
                project_root: dir,
                model: None,
                explicit_trust: Some(TrustLevel::Trusted),
                parent_spent_usd: 0.0,
                consented_folders: None,
            },
        )
        .unwrap();
    let merged_of = |id: &str| {
        listed["workers"]
            .as_array()
            .unwrap()
            .iter()
            .find(|worker| worker["id"] == json!(id))
            .unwrap()["merged"]
            .clone()
    };
    assert_eq!(merged_of("spark-w1"), json!(true), "{listed}");
    assert_eq!(merged_of("databricks-w2"), json!(false), "{listed}");

    // Re-queued after the merge, it starts from the merged commit and lands on top.
    start("databricks-w4");
    let landed = pool
        .dispatch(
            "merge",
            &json!({"ids": ["databricks-w4"]}),
            StartContext {
                project_root: dir,
                model: None,
                explicit_trust: Some(TrustLevel::Trusted),
                parent_spent_usd: 0.0,
                consented_folders: None,
            },
        )
        .unwrap();
    assert_eq!(ids(&landed["merged"]), ["databricks-w4"], "{landed}");
    assert_eq!(file(), "base\nspark\ndatabricks\n");
}

/// Workers start where `merge` lands: the checked-out commit. A checkout one
/// commit ahead of `origin`'s default branch starts its worker on that commit,
/// not on the remote's, and a checkout with no `origin` at all still starts
/// workers. Before, the first started from `origin/main` and the second was
/// refused.
#[cfg(unix)]
#[test]
fn a_worker_starts_from_the_checked_out_commit_not_the_remote_default() {
    let scripts = tempfile::tempdir().unwrap();
    let binary = claiming_worker(scripts.path(), "noop", "");
    let started_on = |dir: &Path, id: &str| {
        let root = tempfile::tempdir().unwrap();
        let pool = pool(1.0, &binary.to_string_lossy(), root.path());
        let started = pool
            .dispatch(
                "start",
                &json!({"id": id, "task": "anything", "spend_cap_usd": 0.2}),
                StartContext {
                    project_root: dir,
                    model: None,
                    explicit_trust: Some(TrustLevel::Trusted),
                    parent_spent_usd: 0.0,
                    consented_folders: None,
                },
            )
            .unwrap();
        let _ = pool.dispatch(
            "stop",
            &json!({}),
            StartContext {
                project_root: dir,
                model: None,
                explicit_trust: Some(TrustLevel::Trusted),
                parent_spent_usd: 0.0,
                consented_folders: None,
            },
        );
        started["base_sha"].as_str().unwrap_or_default().to_string()
    };

    let repo = fixture_repo();
    let dir = repo.path();
    std::fs::write(dir.join("local.txt"), "ahead of origin\n").unwrap();
    git_in(dir, &["add", "local.txt"]);
    git_in(
        dir,
        &[
            "-c",
            "user.name=f",
            "-c",
            "user.email=f@example.com",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "--quiet",
            "-m",
            "local",
        ],
    );
    let head = git(dir, &["rev-parse", "HEAD"]).unwrap();
    assert_ne!(head, git(dir, &["rev-parse", "origin/main"]).unwrap());
    assert_eq!(
        started_on(dir, "w1"),
        head,
        "the worker starts on the checkout's commit"
    );

    git_in(dir, &["remote", "remove", "origin"]);
    assert_eq!(
        started_on(dir, "w2"),
        head,
        "no origin is no reason to refuse"
    );
}
