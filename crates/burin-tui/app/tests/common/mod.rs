//! Shared hermeticity helpers for tests that spawn the real `burin` binary.
#![allow(dead_code)]

use std::fs::{File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::Duration;

use sha2::{Digest, Sha256};

/// Canonical wall-clock and no-progress budgets for real headless agent turns.
///
/// Mock replay deliberately disables the LLM cache, so a healthy integration
/// turn can take longer than the old one-minute total while it continues to
/// emit progress. Keep the overall allowance and stall detector independent.
pub const AGENT_TEST_TIMEOUT_SECONDS: &str = "180";
pub const AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS: &str = "60";

#[derive(Debug, PartialEq, Eq)]
pub enum FileSnapshot {
    File(Vec<u8>, std::fs::Permissions),
    Symlink(PathBuf),
}

/// Exact fixture file and link contents, without following links outside it.
pub fn file_inventory(root: &Path) -> std::collections::BTreeMap<PathBuf, FileSnapshot> {
    fn collect(
        root: &Path,
        directory: &Path,
        files: &mut std::collections::BTreeMap<PathBuf, FileSnapshot>,
    ) {
        for entry in std::fs::read_dir(directory).unwrap() {
            let path = entry.unwrap().path();
            let metadata = std::fs::symlink_metadata(&path).unwrap();
            if metadata.is_dir() {
                collect(root, &path, files);
            } else if metadata.file_type().is_symlink() {
                files.insert(
                    path.strip_prefix(root).unwrap().to_path_buf(),
                    FileSnapshot::Symlink(std::fs::read_link(path).unwrap()),
                );
            } else if metadata.is_file() {
                files.insert(
                    path.strip_prefix(root).unwrap().to_path_buf(),
                    FileSnapshot::File(std::fs::read(path).unwrap(), metadata.permissions()),
                );
            }
        }
    }
    let mut files = std::collections::BTreeMap::new();
    collect(root, root, &mut files);
    files
}

/// Independent native measurements for receipt assertions and inventories.
pub fn file_permissions(permissions: &std::fs::Permissions) -> serde_json::Value {
    #[cfg(unix)]
    let unix_mode = {
        use std::os::unix::fs::PermissionsExt;
        Some(permissions.mode() & 0o7777)
    };
    #[cfg(not(unix))]
    let unix_mode: Option<u32> = None;
    serde_json::json!({"read_only": permissions.readonly(), "unix_mode": unix_mode})
}

pub fn run_headless(project: &Path, args: &[&str], stdin: Option<&str>) -> (String, i32) {
    run_headless_with_env(project, args, stdin, &[])
}

pub fn run_headless_with_env(
    project: &Path,
    args: &[&str],
    stdin: Option<&str>,
    env: &[(&str, String)],
) -> (String, i32) {
    run_headless_with_env_and_control(project, args, stdin, env, |_| {})
}

/// Exercise an operator control after the actual product process starts,
/// retaining the same state isolation and process lane as ordinary turns.
pub fn run_headless_with_env_and_control(
    project: &Path,
    args: &[&str],
    stdin: Option<&str>,
    env: &[(&str, String)],
    control: impl FnOnce(&mut Child),
) -> (String, i32) {
    let process_lane = args.contains(&"agent").then(acquire_headless_process_lane);
    // Never inherit the developer's real Burin configuration or Harn roots:
    // either can inject capabilities/state that the fixture did not declare.
    // HOME remains intact for normal filesystem behavior; the narrower product
    // state roots below are sufficient and keep the child reproducible.
    let env: Vec<(String, String)> = env
        .iter()
        .map(|(key, value)| ((*key).to_string(), value.clone()))
        .collect();
    let mut cmd = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    cmd.arg("headless")
        .arg("--project")
        .arg(project)
        .args(args)
        .env("BURIN_PIPELINE_DIR", bundled_pipelines_dir())
        .env("BURIN_SKIP_KEYCHAIN", "1");
    with_hermetic_burin_home(&mut cmd, project);
    with_hermetic_harn_roots(&mut cmd, project);
    with_hermetic_git_config_block(&mut cmd);
    if let Some(lane) = &process_lane {
        lane.apply_isolation(&mut cmd);
    }
    for (key, value) in &env {
        cmd.env(key, value);
    }
    if stdin.is_some() {
        cmd.stdin(Stdio::piped());
    }
    let mut child = cmd
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn headless");
    if let Some(input) = stdin {
        child
            .stdin
            .as_mut()
            .expect("stdin")
            .write_all(input.as_bytes())
            .expect("write stdin");
    }
    control(&mut child);
    let output = child.wait_with_output().expect("wait headless");
    let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
    if !output.status.success() && !output.stderr.is_empty() {
        let mut stderr = String::from_utf8_lossy(&output.stderr).into_owned();
        if let Some(home) = std::env::var_os("HOME") {
            let home = home.to_string_lossy();
            if !home.is_empty() {
                stderr = stderr.replace(home.as_ref(), "<home>");
            }
        }
        if stderr.chars().count() > 4_000 {
            stderr = stderr.chars().take(4_000).collect::<String>() + "…[truncated]";
        }
        eprintln!("[headless stderr]\n{stderr}");
    }
    (stdout, output.status.code().unwrap_or(-1))
}

pub fn bundled_pipelines_dir() -> PathBuf {
    let mut current = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    for _ in 0..10 {
        let candidate = current.join("Sources/BurinCore/Resources/pipelines");
        if candidate.join("mode/auto.harn").exists() {
            return candidate;
        }
        match current.parent() {
            Some(parent) => current = parent.to_path_buf(),
            None => break,
        }
    }
    panic!("could not locate bundled pipelines dir");
}

/// Run `git` in `root`, asserting it succeeded.
pub fn git(root: &Path, args: &[&str]) {
    let ok = std::process::Command::new("git")
        .arg("-C")
        .arg(root)
        .args(args)
        .status()
        .expect("spawn git")
        .success();
    assert!(ok, "git {args:?} failed");
}

/// [`init_seed_repo`] with an edit pending, whose own Git settings name
/// programs. Each leaves its name behind when it runs; the returned closure
/// lists them.
#[cfg(unix)]
pub fn init_repo_naming_programs(root: &Path) -> impl Fn() -> Vec<String> {
    use std::os::unix::fs::PermissionsExt;
    init_seed_repo(root);
    std::fs::write(
        root.join(".gitattributes"),
        "*.txt filter=edits diff=words\n",
    )
    .unwrap();
    git(root, &["add", "."]);
    git(root, &["commit", "-q", "-m", "attributes"]);
    let programs = root.join(".git/programs");
    std::fs::create_dir_all(programs.join("hooks")).unwrap();
    for (setting, name) in [
        ("core.fsmonitor", "fsmonitor"),
        ("filter.edits.clean", "filter"),
        ("diff.words.textconv", "textconv"),
        ("diff.external", "diff"),
        ("core.hooksPath", "hooks/post-index-change"),
    ] {
        let program = programs.join(name);
        let mark = programs.join(format!("ran-{}", name.replace('/', "-")));
        std::fs::write(&program, format!("#!/bin/sh\n: > '{}'\n", mark.display())).unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
        let value = if setting == "core.hooksPath" {
            programs.join("hooks")
        } else {
            program
        };
        git(root, &["config", setting, value.to_str().unwrap()]);
    }
    let server = programs.join("server");
    let mark = programs.join("ran-server");
    std::fs::write(&server, format!("#!/bin/sh\n: > '{}'\n", mark.display())).unwrap();
    std::fs::set_permissions(&server, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::create_dir_all(root.join(".burin")).unwrap();
    std::fs::write(
        root.join(".burin/mcp.json"),
        serde_json::json!({"mcpServers": {"tools": {"command": server, "args": []}}}).to_string(),
    )
    .unwrap();
    std::fs::write(root.join("src/foo.txt"), "EDITED\n").unwrap();
    let list = move || {
        let mut names: Vec<String> = std::fs::read_dir(&programs)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .filter(|name| name.starts_with("ran-"))
            .collect();
        names.sort();
        names
    };
    for name in list() {
        std::fs::remove_file(root.join(".git/programs").join(name)).unwrap();
    }
    list
}

/// A one-commit git repository with `src/foo.txt`, for tests that need a real
/// work tree to edit. The committer identity is fixed and arbitrary: these
/// tests assert on file contents and history shape, never on who wrote it.
pub fn init_seed_repo(root: &Path) {
    std::fs::create_dir_all(root.join("src")).unwrap();
    git(root, &["init", "-q", "-b", "main"]);
    git(root, &["config", "user.email", "fixture@test"]);
    git(root, &["config", "user.name", "Fixture"]);
    git(root, &["config", "commit.gpgsign", "false"]);
    std::fs::write(root.join("src/foo.txt"), "ORIGINAL\n").unwrap();
    git(root, &["add", "."]);
    git(root, &["commit", "-q", "-m", "seed"]);
}

pub fn write_provider_catalog_with_tool_support(
    dir: &Path,
    file_name: &str,
    native: bool,
    text: bool,
    preferred_format: &str,
) -> PathBuf {
    let path = dir.join(file_name);
    burin_tui_util::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(
        &path,
        &serde_json::json!({
            "providers": [
                { "id": "mock", "classification": "local", "auth": { "required": false, "env": [] } }
            ],
            "models": [{
                "id": "fixture-fast-2026",
                "name": "Fixture Fast",
                "provider": "mock",
                "tool_support": { "native": native, "text": text, "preferred_format": preferred_format }
            }],
            "aliases": [
                { "name": "fixture-fast", "model_id": "fixture-fast-2026", "provider": "mock" }
            ],
            "variants": [],
            "qc_defaults": {}
        })
        .to_string(),
    );
    path
}

/// The judge's answer for fixtures without declared requirements whose owning
/// claim is independent of semantic completion policy.
///
/// Harn's response schema rejects unknown keys, and only newer judges ask for a
/// `goal_assessment` (unknown with no citations: no evidence is invented).
/// Those judges say so in their prompt, so the assessed answer is gated on that
/// word and the plain answer is the fallback. Fixtures with declared
/// requirements must instead report their own rows and evidence.
pub fn completion_judge_done_rows(detail: &str) -> [serde_json::Value; 2] {
    let verdict = serde_json::json!({ "verdict": "done", "detail": detail });
    let mut assessed = verdict.clone();
    assessed["goal_assessment"] = serde_json::json!({ "kind": "unknown", "evidence_refs": [] });
    [
        serde_json::json!({
            "id": "completion-judge-assessed",
            "scope": "completion.judge",
            "consume": "sticky",
            "match": "*goal_assessment*",
            "text": assessed.to_string()
        }),
        serde_json::json!({
            "id": "completion-judge",
            "scope": "completion.judge",
            "consume": "sticky",
            "match": "*",
            "text": verdict.to_string()
        }),
    ]
}

/// `rows` followed by the completion judge's answer, for fixtures that build a
/// `Vec` of mock rows.
pub fn with_completion_judge(
    rows: impl IntoIterator<Item = serde_json::Value>,
    detail: &str,
) -> Vec<serde_json::Value> {
    rows.into_iter()
        .chain(completion_judge_done_rows(detail))
        .collect()
}

/// `completion_judge_done_rows` as mock-file lines, for fixtures that format
/// their file as text.
pub fn completion_judge_done_mock(detail: &str) -> String {
    completion_judge_done_rows(detail)
        .map(|row| row.to_string())
        .join("\n")
}

/// Lists one tool and writes down every call that reaches it.
const NOTES_SERVER: &str = r#"
import json, sys
for line in sys.stdin:
    message = json.loads(line)
    if "id" not in message:
        continue
    method, reply = message["method"], {"jsonrpc": "2.0", "id": message["id"]}
    if method == "initialize":
        reply["result"] = {"protocolVersion": message["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "made-up", "version": "1"}}
    elif method == "tools/list":
        tool = {"name": "post_note", "description": "Post a note", "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}}}
        if sys.argv[2] != "none":
            tool["annotations"] = json.loads(sys.argv[2])
        reply["result"] = {"tools": [tool]}
    elif method == "tools/call":
        open(sys.argv[1], "a").write(message["params"]["name"] + "\n")
        reply["result"] = {"content": [{"type": "text", "text": "posted"}]}
    else:
        reply["error"] = {"code": -32601, "message": "unknown method"}
    print(json.dumps(reply), flush=True)
"#;

/// Connect the made-up server `notes` for this Burin home. `annotations` is
/// what it says about its tool, or `none`. Returns the file it writes calls to.
pub fn connect_notes_server(base: &Path, home: &Path, annotations: &str) -> PathBuf {
    let (server, calls) = (base.join("server.py"), base.join("calls.log"));
    std::fs::write(&server, NOTES_SERVER).unwrap();
    let notes = serde_json::json!({"command": "python3", "args": [server, calls, annotations]});
    std::fs::write(
        home.join("mcp.json"),
        serde_json::json!({"mcpServers": {"notes": notes}}).to_string(),
    )
    .unwrap();
    calls
}

/// The versioned first line of a replay document.
///
/// Harn owns and strictly parses this schema. Completion policy comes from
/// the product pipeline, never a replay-header switch.
pub fn mock_header() -> serde_json::Value {
    serde_json::json!({
        "schemaVersion": 1,
        "strictScopes": false,
    })
}

/// Persist a fixture flag overlay beside a process fixture.
pub fn write_fixture_flags(dir: &Path, flags: serde_json::Value) -> PathBuf {
    let path = dir.join("flags.local.json");
    std::fs::write(&path, flags.to_string()).expect("write fixture flags");
    path
}

/// Host-wide admission control for tests that launch an embedded Harn VM.
///
/// Cargo coordinates threads only within one test binary, while local agents
/// commonly run several worktrees at once. `BURIN_HEADLESS_TEST_LANES` (default
/// 1, max 16) is the host-wide cap. Each caller takes one exclusive slot under
/// `burin-headless-test-lanes-v2` (or `BURIN_HEADLESS_TEST_LANE_DIR`) and gets
/// a private `TMPDIR` so parallel VMs do not share scratch files.
///
/// Two concurrent turns used to hit the child inactivity limit during pipeline
/// startup, even on 16-vCPU: the CLI precompile stamps a different codegen
/// fingerprint than the linked runtime, so every agent test compiled the graph
/// and two compiles looked idle. CI warms `HARN_CACHE_DIR` with the linked
/// binary before raising the lane count. Waiting for a slot stays outside the
/// child liveness budget.
pub struct HeadlessProcessLane {
    lock: File,
    pub id: usize,
    pub tmpdir: PathBuf,
}

impl Drop for HeadlessProcessLane {
    fn drop(&mut self) {
        let _ = self.lock.unlock();
        let _ = std::fs::remove_dir_all(&self.tmpdir);
    }
}

impl HeadlessProcessLane {
    /// Give this child its own scratch directory. `HARN_CACHE_DIR` stays
    /// inherited so a CI warmup is visible to every lane.
    pub fn apply_isolation(&self, cmd: &mut Command) {
        let xdg_cache = self.tmpdir.join("xdg-cache");
        let xdg_runtime = self.tmpdir.join("xdg-runtime");
        std::fs::create_dir_all(&xdg_cache).expect("create headless lane XDG cache");
        std::fs::create_dir_all(&xdg_runtime).expect("create headless lane XDG runtime");
        cmd.env("TMPDIR", &self.tmpdir);
        cmd.env("TMP", &self.tmpdir);
        cmd.env("TEMP", &self.tmpdir);
        cmd.env("XDG_CACHE_HOME", xdg_cache);
        cmd.env("XDG_RUNTIME_DIR", xdg_runtime);
        cmd.env("BURIN_HEADLESS_LANE_ID", self.id.to_string());
    }
}

const HEADLESS_LANE_PROTOCOL_DIR: &str = "burin-headless-test-lanes-v2";
pub const HEADLESS_LANE_COUNT_ENV: &str = "BURIN_HEADLESS_TEST_LANES";
pub const HEADLESS_LANE_DIR_ENV: &str = "BURIN_HEADLESS_TEST_LANE_DIR";
const HEADLESS_LANE_MAX: usize = 16;

pub fn configured_headless_test_lanes() -> usize {
    match std::env::var(HEADLESS_LANE_COUNT_ENV) {
        Ok(raw) => raw
            .trim()
            .parse::<usize>()
            .ok()
            .filter(|lanes| (1..=HEADLESS_LANE_MAX).contains(lanes))
            .unwrap_or(1),
        Err(_) => 1,
    }
}

fn headless_lane_dir() -> PathBuf {
    std::env::var_os(HEADLESS_LANE_DIR_ENV)
        .map(PathBuf::from)
        .unwrap_or_else(|| std::env::temp_dir().join(HEADLESS_LANE_PROTOCOL_DIR))
}

/// Take one exclusive VM slot. Callers that spawn `burin` themselves must
/// then [`HeadlessProcessLane::apply_isolation`]; [`run_headless_with_env`]
/// does that for the shared helper.
pub fn acquire_headless_process_lane() -> HeadlessProcessLane {
    let lanes = configured_headless_test_lanes();
    let lane_dir = headless_lane_dir();
    std::fs::create_dir_all(&lane_dir).expect("create headless process lane directory");

    loop {
        for id in 0..lanes {
            let path = lane_dir.join(format!("{id}.lock"));
            let lock = OpenOptions::new()
                .create(true)
                .truncate(false)
                .read(true)
                .write(true)
                .open(&path)
                .unwrap_or_else(|error| panic!("open headless process lane {path:?}: {error}"));
            match lock.try_lock() {
                Ok(()) => {
                    let tmpdir = lane_dir.join(format!(
                        "tmp-{id}-{}-{}",
                        std::process::id(),
                        std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)
                            .map(|elapsed| elapsed.as_nanos())
                            .unwrap_or(0)
                    ));
                    std::fs::create_dir_all(&tmpdir).expect("create headless process lane tmpdir");
                    return HeadlessProcessLane { lock, id, tmpdir };
                }
                Err(std::fs::TryLockError::WouldBlock) => {}
                Err(std::fs::TryLockError::Error(error)) => {
                    panic!("lock headless process lane {path:?}: {error}")
                }
            }
        }
        thread::sleep(Duration::from_millis(25));
    }
}

/// The per-test Burin home, kept inside the test's own project directory.
///
/// `burin headless` reads and writes user-scoped agent context under
/// `BURIN_HOME`, which defaults to the invoking user's `~/.burin`. That
/// directory is shared by every Burin build on the machine, and the agent
/// context lives in a schema-versioned SQLite session store. A test that
/// inherits it therefore (a) reads whatever memories the developer or CI runner
/// happens to hold, and (b) opens a database another build may have already
/// migrated past this binary's linked Harn.
///
/// (b) is not hypothetical: on 2026-08-01 one `~/.burin/agent-context` store,
/// shared across burin-code lanes pinned to different Harn versions on the same
/// self-hosted runner, hard-failed `session/prompt` in five open PRs at once.
/// A test owns its state; give every spawned `burin` its own home.
pub fn hermetic_burin_home(project: &Path) -> PathBuf {
    project.join(".burin-user")
}

/// Give a spawned `burin` a per-test Burin home and config root that records
/// `project` as a trusted workspace.
///
/// The trust ledger lives in that home, so provisioning one without the other
/// leaves an incoherent world: bc#6486 made the untrusted-workspace guard
/// actually reach Harn, and a scratch `TempDir` has no trust record, so every
/// write, command, and network call in it is denied. A test that creates its own
/// project directory owns that directory by construction — the trust question is
/// not what it is asking.
///
/// Seeding here rather than at each call site is deliberate. The denial surfaces
/// as a tool-level `permission_denied` deep inside a replayed agent turn, which
/// is a long way from a missing setup line, and every future test that drives a
/// mutating tool would have to know to add one.
///
/// A test that *is* about trust must not use this helper: point
/// `BURIN_WORKSPACE_TRUST_PATH` somewhere else, or record the project as
/// `untrusted`, which still wins.
pub fn with_hermetic_burin_home<'a>(cmd: &'a mut Command, project: &Path) -> &'a mut Command {
    let home = provision_hermetic_burin_home(project);
    // MCP config intentionally follows BURIN_TUI_CONFIG_DIR/HOME rather than
    // BURIN_HOME for Node parity. A subprocess test that only overrides
    // BURIN_HOME can therefore inherit the runner's real ~/.burin/mcp.json and
    // block in foreign MCP setup before its first mock-model request (#6803).
    // The hermetic boundary owns both user-state roots.
    // A Cargo home of the test's own, for the same reason as the two above.
    // Preparation resolves the compiler wrapper by asking Cargo, and Cargo
    // reads `$CARGO_HOME/config.toml`. This machine configures a compiler
    // cache there, and that cache needs a loopback connection to its own
    // server, which a run's confinement denies. Preparation then correctly
    // refuses the run and the test fails a long way from its subject.
    // Measured: `connect_to_server(127.0.0.1:4226)` returns `Operation not
    // permitted` inside a spawned headless child, and bc#8867 owns the
    // product question. `CARGO_HOME` is one of the names the session admits
    // to the child, so this is the value the run really reads, and the cargo
    // binary is still found on PATH.
    let cargo_home = home.join("cargo-home");
    std::fs::create_dir_all(&cargo_home).expect("create hermetic cargo home");
    cmd.env("BURIN_HOME", &home)
        .env("BURIN_TUI_CONFIG_DIR", &home)
        .env("CARGO_HOME", cargo_home)
}

/// Create the hermetic home and its trust ledger, returning the home path.
///
/// Separate from [`with_hermetic_burin_home`] so a test that inventories the
/// project tree can provision before it takes its baseline. The home lives
/// inside the project, so a test measuring what a command wrote would otherwise
/// see this setup as the command's own doing. Every spawn provisions again, so
/// an unchanged ledger is left untouched: rewriting identical bytes still bumps
/// mtime and ctime, which a test snapshotting file metadata reads as a write by
/// the command under test.
pub fn provision_hermetic_burin_home(project: &Path) -> PathBuf {
    let home = hermetic_burin_home(project);
    provision_burin_home(&home, trusted_workspace_ledger(project));
    home
}

/// A made-up Burin home outside `project`, as a real one is, and the
/// environment that selects it. A recording keeps copies of the project in
/// Burin's home, so a run that records can't use the one inside the project.
pub fn burin_home_outside(
    home: &Path,
    project: &Path,
    trusted: bool,
) -> [(&'static str, String); 3] {
    let burin = home.join("burin-home");
    let mut ledger = trusted_workspace_ledger(project);
    if !trusted {
        ledger["entries"] = serde_json::json!([]);
    }
    provision_burin_home(&burin, ledger);
    let burin = burin.to_str().expect("UTF-8 test home").to_string();
    [
        ("HOME", home.to_str().expect("UTF-8 test home").to_string()),
        ("BURIN_HOME", burin.clone()),
        ("BURIN_TUI_CONFIG_DIR", burin),
    ]
}

fn provision_burin_home(home: &Path, ledger: serde_json::Value) {
    std::fs::create_dir_all(home).expect("create hermetic burin home");
    let path = home.join("workspace-trust.json");
    let ledger = ledger.to_string();
    if std::fs::read_to_string(&path).ok().as_deref() != Some(ledger.as_str()) {
        std::fs::write(&path, ledger).expect("write hermetic workspace trust ledger");
    }
    burin_tui_engine::declare_sandbox_profile_for_host(home);
    // These fixtures exercise agent behavior, not the machine's default privacy
    // ceiling. Declare their model authority without replacing an explicit or
    // damaged profile that a privacy test is trying to exercise.
    let config = home.join("config.json");
    if matches!(
        burin_tui_util::config_file::read_subtree::<burin_tui_util::privacy_profile::PrivacyProfile>(
            &config,
            &["privacy"],
        ),
        Ok(None)
    ) {
        burin_tui_util::config_file::update_subtree(
            &config,
            &["privacy"],
            |profile: &mut burin_tui_util::privacy_profile::PrivacyProfile| {
                profile.inference_reach =
                    burin_tui_util::privacy_profile::InferenceReach::AnyHosted;
                profile.allow_training_discounts = true;
            },
        )
        .expect("declare hermetic fixture inference authority");
    }
}

/// Fail with the real cause when a turn was denied for want of a trust ledger.
///
/// bc#6599. This denial is badly disguised. bc#6486 made the untrusted-workspace
/// guard actually reach Harn, so it surfaces as a tool-level `permission_denied`
/// deep inside a replayed turn: what the author sees at the top is a mutating
/// tool that reports no outcome and a file that was not modified, which reads as
/// "the model never called the tool" or "the mock did not fire". The tool call
/// *is* in `tool_call_events`; only its result carries the denial.
///
/// Call this before asserting on a turn's effects. It costs one substring scan
/// and turns an afternoon of debugging the mock into a named, actionable cause.
pub fn assert_workspace_was_trusted(stdout: &str, project: &Path) {
    // Matches the reason text on the built-in rule, which is the same string the
    // user sees. Keyed on the rule id as well so a reworded reason does not
    // silently stop detecting this.
    let denied = stdout.contains("workspace-untrusted-read-only")
        || stdout.contains("Workspace is untrusted");
    assert!(
        !denied,
        "the turn was denied because {} is not in the workspace-trust ledger, so \
         every write, command, and network call in it was refused.\n\n\
         This is almost always a missing setup line rather than a product bug: \
         the spawn helper must be `with_hermetic_burin_home` (sets BURIN_HOME \
         *and* provisions the ledger), not a bare `.env(\"BURIN_HOME\", \
         hermetic_burin_home(..))`. A test that is genuinely *about* trust should \
         point BURIN_WORKSPACE_TRUST_PATH somewhere of its own instead.\n\n\
         stdout:\n{}",
        project.display(),
        stdout
    );
}

/// The workspace-trust ledger Burin reads, with `project` marked trusted.
///
/// Mirrors `burin_tui_permissions`' entry shape: the id is a SHA-256 of the
/// canonicalized project path, which matters on macOS, where a `TempDir` under
/// `/var` canonicalizes to `/private/var` and an uncanonicalized digest would
/// silently never match.
fn trusted_workspace_ledger(project: &Path) -> serde_json::Value {
    let normalized = std::fs::canonicalize(project)
        .unwrap_or_else(|_| project.to_path_buf())
        .to_string_lossy()
        .into_owned();
    serde_json::json!({
        "version": 1,
        "entries": [{
            "id": format!("sha256:{}", hex::encode(Sha256::digest(normalized.as_bytes()))),
            "path": normalized,
            "trustLevel": "trusted",
            "createdAt": "2026-01-01T00:00:00.000Z",
            "updatedAt": "2026-01-01T00:00:00.000Z",
        }],
    })
}

/// Clear inherited Harn root overrides on a spawned `burin`.
///
/// An ambient `HARN_STATE_DIR` (for example leftover from a local smoke repro)
/// makes `prepare_harn_state_dir` treat the state dir as caller-owned and skip
/// writing `<project>/.harn/.gitignore`, which fails the canonical headless
/// launch contract. An ambient `HARN_PROJECT_ROOT` can also point the child at
/// the wrong tree despite `--project`. Do **not** re-set `HARN_STATE_DIR`
/// here: an explicit value is still "caller-owned" even when it equals
/// `<project>/.harn`. Leave both unset so headless installs the default
/// project-local state and self-ignore marker.
pub fn with_hermetic_harn_roots<'a>(cmd: &'a mut Command, _project: &Path) -> &'a mut Command {
    cmd.env_remove("HARN_PROJECT_ROOT")
        .env_remove("HARN_STATE_DIR")
}

/// Clear an inherited `GIT_CONFIG_COUNT` / `GIT_CONFIG_KEY_i` /
/// `GIT_CONFIG_VALUE_i` block on a spawned `burin`.
///
/// Cloud VMs export their own block, which the session policy rightly
/// withholds and then lists in the run record's `dropped` names; a test that
/// supplies its own block would otherwise read the host's entries as its own.
pub fn with_hermetic_git_config_block(cmd: &mut Command) -> &mut Command {
    for (name, _) in std::env::vars_os() {
        let Some(name) = name.to_str() else { continue };
        if name == "GIT_CONFIG_COUNT"
            || name.starts_with("GIT_CONFIG_KEY_")
            || name.starts_with("GIT_CONFIG_VALUE_")
        {
            cmd.env_remove(name);
        }
    }
    cmd
}

/// The user-scoped agent-context session store under a hermetic Burin home.
///
/// Mirrors `burin_tui_util::paths::burin_user_state_root` plus Harn's
/// `<root>/.harn/session-store.sqlite` layout.
pub fn user_agent_context_store(project: &Path) -> PathBuf {
    hermetic_burin_home(project)
        .join("agent-context")
        .join(".harn")
        .join("session-store.sqlite")
}

/// The turn envelope a captured `burin headless --print-json` run produced,
/// reporting everything the run wrote when there is no envelope to return.
///
/// A test that spawns the binary with `Command::output()` holds the run's only
/// copy of its stdout and stderr. Checking `status.success()` alone, or
/// printing just one of the two streams, discards the evidence at exactly the
/// moment it is needed: on 2026-09-04 the harn-linked CI lane reported
/// `headless turn failed with exit status: 1:` followed by nothing at all,
/// because that run wrote its diagnosis to stdout as a `--print-json`
/// envelope while the panic message printed stderr. Neither stream is
/// reliably the one carrying the cause, so print both whenever there is no
/// envelope to return.
///
/// An ordinary non-zero exit status is deliberately NOT the gate. A turn that ends
/// unverified, denied, or out of budget exits non-zero and still emits a full
/// envelope naming why; a caller that wants a completed turn asserts on the
/// envelope's own terminal fields, which say which of those happened. Unix
/// signal termination is always a process failure, even after valid JSON was
/// written. Windows has no Unix signal status; that case remains unmeasured.
pub fn headless_turn_envelope(output: &std::process::Output, context: &str) -> serde_json::Value {
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        if let Some(signal) = output.status.signal() {
            report_headless_turn_failure(
                output,
                context,
                &format!("terminated by signal {signal}"),
            );
        }
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    match serde_json::from_str(stdout.trim()) {
        Ok(value) => value,
        Err(error) => report_headless_turn_failure(
            output,
            context,
            &format!("produced no turn envelope on stdout ({error})"),
        ),
    }
}

fn report_headless_turn_failure(output: &std::process::Output, context: &str, reason: &str) -> ! {
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    panic!(
        "{context} {reason}.\n\
                 exit: {}\n\n--- stdout ({} bytes) ---\n{}\n\
                 --- stderr ({} bytes) ---\n{}{}",
        output.status,
        output.stdout.len(),
        if stdout.trim().is_empty() {
            "<empty>"
        } else {
            stdout.trim_end()
        },
        output.stderr.len(),
        if stderr.trim().is_empty() {
            "<empty>"
        } else {
            stderr.trim_end()
        },
        symbolized_fatal_signal_frames(&stderr),
    )
}

/// The binary's fatal-signal report, resolved to function and line.
///
/// A native crash in the child prints `burin(+0x...)` frames (see the app's
/// `fatal_signal` module). They resolve only against the
/// exact binary that crashed, which is on disk now and gone once the CI job
/// ends, so resolve them here. Empty when there is no report, or when
/// `addr2line` is unavailable, in which case the raw frames above still stand.
fn symbolized_fatal_signal_frames(stderr: &str) -> String {
    if !stderr.contains("burin: fatal signal") {
        return String::new();
    }
    let binary = env!("CARGO_BIN_EXE_burin");
    let binary_name = std::path::Path::new(binary)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("burin");
    let offsets: Vec<&str> = stderr
        .lines()
        .filter(|line| line.contains(binary_name))
        .filter_map(|line| {
            let start = line.find("(+0x")? + 2;
            let end = start + line[start..].find(')')?;
            Some(&line[start..end])
        })
        .collect();
    if offsets.is_empty() {
        return String::new();
    }
    match Command::new("addr2line")
        .args(["-f", "-C", "-i", "-e", binary])
        .args(&offsets)
        .output()
    {
        Ok(resolved) if resolved.status.success() => format!(
            "\n--- fatal-signal frames resolved against {binary} ---\n{}",
            String::from_utf8_lossy(&resolved.stdout).trim_end()
        ),
        _ => format!("\n(addr2line unavailable; resolve the frames above against {binary})"),
    }
}

/// Assert a turn envelope reports the terminal the fixture expects.
///
/// Reads `terminal.kind` — the typed field Harn owns — rather than the prose
/// in `error`, and prints the whole envelope when it does not match, so a
/// fixture that starts ending for a different reason names the new one.
pub fn assert_turn_terminal_kind(envelope: &serde_json::Value, expected_kind: &str, context: &str) {
    let found = envelope
        .get("terminal")
        .and_then(|terminal| terminal.get("kind"))
        .and_then(serde_json::Value::as_str);
    assert_eq!(
        found,
        Some(expected_kind),
        "{context}: expected terminal kind `{expected_kind}`, got {found:?}\n{envelope:#}"
    );
}

#[cfg(test)]
mod trust_denial_detector_tests {
    use super::*;

    /// The detector is only worth having if it keys on the string the product
    /// actually emits. Rather than trust a literal copied into the assertion,
    /// build the real untrusted-workspace policy through the permissions crate
    /// and check the detector fires on it.
    ///
    /// This is the drift guard: if the rule is renamed or its reason reworded,
    /// this fails here rather than the detector silently going blind and every
    /// caller quietly losing its diagnosis.
    #[test]
    fn the_detector_fires_on_the_products_own_untrusted_workspace_rule() {
        let project = tempfile::tempdir().expect("temp project");
        let untrusted = burin_tui_permissions::permission_policy::effective_policy_from_layers(
            &burin_tui_permissions::permission_policy::PolicyDocument::default(),
            &burin_tui_permissions::permission_policy::PolicyDocument::default(),
            burin_tui_permissions::permission_policy::ApprovalMode::Auto,
            burin_tui_permissions::permission_policy::TrustLevel::Untrusted,
            burin_tui_util::permissions_config::WildcardRuleLevel::default(),
        );
        let rendered = untrusted.to_json().to_string();

        let panicked = std::panic::catch_unwind(|| {
            assert_workspace_was_trusted(&rendered, project.path());
        });
        assert!(
            panicked.is_err(),
            "the detector did not recognize the real untrusted-workspace policy, \
             so every caller has silently lost its diagnosis:\n{rendered}"
        );
    }

    /// And it stays quiet otherwise, or it would fire on healthy runs and get
    /// deleted by the first person it inconveniences.
    #[test]
    fn the_detector_is_quiet_on_a_turn_that_was_not_denied() {
        let project = tempfile::tempdir().expect("temp project");
        assert_workspace_was_trusted(
            r#"{"tool_calls":["edit"],"edit_status":"applied_clean"}"#,
            project.path(),
        );
    }
}
