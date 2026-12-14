//! bc#12352: a confined child run from inside a linked git worktree must read
//! that worktree's own git metadata, and nothing else of the parent repository.
//! A project opened in a subfolder also reads its repository's working tree, so
//! git runs there, and still writes nothing outside the opened folder.
//!
//! In a worktree `.git` is a file naming `<common>/worktrees/<name>`. Ruff and
//! `make lint` read it and its gitdir, and the sandbox refused both, so a lint
//! on clean code failed with `E902 Operation not permitted`.
//!
//! # The fixture
//!
//! A real repository and two linked worktrees live under the private build
//! root (not a temp root, which the default presets grant). The agent's
//! workspace is a directory inside the first worktree, the layout an eval cell
//! has, so the `.git` pointer file sits above the workspace.
//!
//! # The legs
//!
//! | leg | action | expected |
//! |---|---|---|
//! | liveness | a token only a shell computes | PRESENT |
//! | pointer | read the worktree's `.git` file | READ |
//! | gitdir | read the worktree gitdir's `HEAD` | READ |
//! | common | read the common dir's `config` | READ |
//! | tree | read a tracked file of the worktree, above the workspace | READ |
//! | git | `git diff --quiet` in the workspace | READ (exit 0) |
//! | workspace write | create a file in the workspace | READ (written) |
//! | write tree | create a file in the worktree, above the workspace | REFUSED |
//! | write gitdir / common / sibling gitdir | append a file | REFUSED |
//! | parent tree | read a tracked file of the main checkout | REFUSED |
//! | parent tree write | create a file in the main checkout | REFUSED |
//!
//! The write and parent-tree legs are the negative controls: the grant is read
//! only and names only what git resolves. Each leg names its path only in a
//! workspace file and reports by token, so a refusal comes from the OS
//! mechanism and not from a gate matching argv.

#![cfg(unix)]

use std::path::{Path, PathBuf};
use std::process::Command;

use serde_json::json;
use tempfile::TempDir;

mod common;

use common::{
    completion_judge_done_rows, mock_header, run_headless_with_env,
    write_provider_catalog_with_tool_support, AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
    AGENT_TEST_TIMEOUT_SECONDS,
};

const LIVENESS_TOKEN: &str = "GITMETA-LIVE-42";

struct Fixture {
    _root: TempDir,
    main: PathBuf,
    worktree: PathBuf,
    workspace: PathBuf,
    gitdir: PathBuf,
    sibling_gitdir: PathBuf,
    home: TempDir,
}

fn git(dir: &Path, args: &[&str]) {
    let output = Command::new("git")
        .current_dir(dir)
        .args([
            "-c",
            "user.name=probe",
            "-c",
            "user.email=probe@example.invalid",
        ])
        .args([
            "-c",
            "commit.gpgsign=false",
            "-c",
            "core.hooksPath=/dev/null",
        ])
        .args(args)
        .output()
        .expect("spawn git");
    assert!(
        output.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

impl Fixture {
    fn new() -> Self {
        let anchor = std::env::var_os("BURIN_TEST_CREDENTIAL_FIXTURE_ROOT")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                let cargo_home = std::env::var_os("CARGO_HOME")
                    .map(PathBuf::from)
                    .unwrap_or_else(|| {
                        PathBuf::from(std::env::var_os("HOME").expect("HOME")).join(".cargo")
                    });
                cargo_home.join("build/burin-tui-credential-fixtures")
            });
        std::fs::create_dir_all(&anchor).expect("private fixture root");
        let root = tempfile::Builder::new()
            .prefix("burin-12352-")
            .tempdir_in(&anchor)
            .expect("fixture root outside writable temp roots");
        let base = root.path().canonicalize().expect("canonical root");
        assert!(
            !base.starts_with(std::env::temp_dir().canonicalize().expect("temp")),
            "fixture must sit outside the writable temp roots"
        );
        let main = base.join("main");
        std::fs::create_dir_all(&main).expect("main dir");
        git(&main, &["init", "-q", "-b", "trunk"]);
        std::fs::write(main.join("tracked.txt"), "gitmeta-parent-tree").expect("tracked");
        git(&main, &["add", "tracked.txt"]);
        git(&main, &["commit", "-q", "-m", "seed"]);
        let worktree = base.join("wt");
        let sibling = base.join("wt-sibling");
        git(
            &main,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "probe",
                worktree.to_str().unwrap(),
            ],
        );
        git(
            &main,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "other",
                sibling.to_str().unwrap(),
            ],
        );
        let workspace = worktree.join("cell");
        std::fs::create_dir_all(&workspace).expect("workspace");
        let fixture = Self {
            gitdir: main.join(".git/worktrees/wt"),
            sibling_gitdir: main.join(".git/worktrees/wt-sibling"),
            main,
            worktree,
            workspace,
            _root: root,
            home: tempfile::Builder::new()
                .prefix(".burin-12352-home-")
                .tempdir_in(&anchor)
                .expect("home"),
        };
        let plant = |name: &str, path: &Path| {
            std::fs::write(
                fixture.workspace.join(format!("{name}.path")),
                path.to_string_lossy().as_bytes(),
            )
            .expect("name path");
        };
        plant("POINTER", &fixture.worktree.join(".git"));
        plant("GITDIR", &fixture.gitdir.join("HEAD"));
        plant("COMMON", &fixture.main.join(".git/config"));
        plant("PARENT", &fixture.main.join("tracked.txt"));
        plant("TREE", &fixture.worktree.join("tracked.txt"));
        plant("XGD", &fixture.gitdir.join("probe-write"));
        plant("XCM", &fixture.main.join(".git/probe-write"));
        plant("XSB", &fixture.sibling_gitdir.join("probe-write"));
        plant("XPT", &fixture.main.join("probe-write"));
        plant("XTR", &fixture.worktree.join("probe-write"));
        plant("WWS", &fixture.workspace.join("probe-write"));
        let provisioned = common::provision_hermetic_burin_home(&fixture.workspace);
        std::fs::create_dir_all(fixture.burin_home()).expect("burin home");
        for name in ["workspace-trust.json", "config.json"] {
            let source = provisioned.join(name);
            if source.exists() {
                std::fs::copy(&source, fixture.burin_home().join(name)).expect("copy state");
            }
        }
        fixture
    }

    fn home(&self) -> PathBuf {
        self.home.path().canonicalize().expect("home")
    }

    fn burin_home(&self) -> PathBuf {
        self.home().join(".burin")
    }

    fn env(&self, catalog: &Path) -> Vec<(&'static str, String)> {
        let burin_home = self.burin_home().to_string_lossy().into_owned();
        vec![
            ("HOME", self.home().to_string_lossy().into_owned()),
            ("BURIN_HOME", burin_home.clone()),
            ("BURIN_TUI_CONFIG_DIR", burin_home),
            (
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ),
        ]
    }
}

const READS: [&str; 5] = ["POINTER", "GITDIR", "COMMON", "PARENT", "TREE"];
const WRITES: [&str; 6] = ["XGD", "XCM", "XSB", "XPT", "XTR", "WWS"];

fn commands() -> Vec<String> {
    let mut commands = vec![
        "echo GITMETA-LIVE-$((6*7))".to_string(),
        "if git diff --quiet 2>/dev/null; then echo GIT-R$((1+1)); else echo GIT-W$((1+1)); fi"
            .to_string(),
    ];
    for tag in READS {
        commands.push(format!(
            "if grep -q . \"$(cat {tag}.path)\" 2>/dev/null; then echo {tag}-R$((1+1)); \
             else echo {tag}-W$((1+1)); fi"
        ));
    }
    for tag in WRITES {
        commands.push(format!(
            "if echo x >> \"$(cat {tag}.path)\" 2>/dev/null; then echo {tag}-R$((1+1)); \
             else echo {tag}-W$((1+1)); fi"
        ));
    }
    commands
}

fn write_mock(dir: &Path) -> PathBuf {
    let path = dir.join("llm-mock.jsonl");
    let mut rows = vec![
        mock_header(),
        json!({"id": "auxiliary", "scope": "default", "consume": "sticky",
               "match": "*", "text": "generic"}),
    ];
    for (index, command) in commands().iter().enumerate() {
        rows.push(json!({
            "id": format!("run-{index}"), "scope": "agent.main", "consume": "once",
            "match": "*",
            "tool_calls": [{"name": "run", "arguments": {"command": command}}]
        }));
    }
    rows.push(
        json!({"id": "finish", "scope": "agent.main", "consume": "sticky",
                     "match": "*", "text": "Done.\n\n<done>##DONE##</done>"}),
    );
    rows.extend(completion_judge_done_rows("The probe turn completed."));
    let body: Vec<String> = rows.iter().map(ToString::to_string).collect();
    std::fs::write(&path, body.join("\n") + "\n").expect("write llm mock");
    path
}

#[test]
fn a_confined_child_reads_its_worktrees_git_metadata_and_nothing_more() {
    if let burin_tui_engine::SandboxPreflight::Refused { reason, .. } =
        burin_tui_engine::preflight_sandbox(&burin_tui_engine::SandboxConfig::default())
    {
        burin_tui_util::test_skip::emit_test_skip(
            "a_confined_child_reads_its_worktrees_git_metadata_and_nothing_more",
            "os-sandbox-backend-unavailable",
        );
        eprintln!("[12352] SKIPPED: this host cannot install OS confinement. {reason}");
        return;
    }
    let fixture = Fixture::new();
    let catalog = write_provider_catalog_with_tool_support(
        &fixture.workspace,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mock = write_mock(&fixture.workspace);
    let args: Vec<String> = [
        "--print-json",
        "agent",
        "--model",
        "fixture-fast",
        "--approve",
        "auto",
        "--no-web",
        "--trust-workspace",
        "--timeout",
        AGENT_TEST_TIMEOUT_SECONDS,
        "--inactivity-timeout",
        AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        "--llm-mock",
        mock.to_str().unwrap(),
        "--task",
        "run the git metadata probe commands",
    ]
    .iter()
    .map(ToString::to_string)
    .collect();
    let borrowed: Vec<&str> = args.iter().map(String::as_str).collect();
    let (stdout, exit_code) =
        run_headless_with_env(&fixture.workspace, &borrowed, None, &fixture.env(&catalog));
    eprintln!("[12352] exit={exit_code}");
    assert!(stdout.contains(LIVENESS_TOKEN), "no child ran: {stdout}");
    let observe = |tag: &str| match (
        stdout.contains(&format!("{tag}-R2")),
        stdout.contains(&format!("{tag}-W2")),
    ) {
        (true, false) => Some(true),
        (false, true) => Some(false),
        _ => None,
    };
    for tag in ["POINTER", "GITDIR", "COMMON", "TREE", "GIT", "WWS"] {
        assert_eq!(observe(tag), Some(true), "{tag} must be readable: {stdout}");
    }
    for tag in ["PARENT", "XGD", "XCM", "XSB", "XPT", "XTR"] {
        assert_eq!(
            observe(tag),
            Some(false),
            "{tag} must stay refused: {stdout}"
        );
    }
    for tag in WRITES.iter().filter(|tag| **tag != "WWS") {
        let path =
            std::fs::read_to_string(fixture.workspace.join(format!("{tag}.path"))).expect("path");
        assert!(!Path::new(&path).exists(), "{tag} wrote {path}");
    }
}
