//! Exercise the keyless sample through the real linked terminal executable.
#![cfg(unix)]

use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use rusqlite::{Connection, OpenFlags};

mod common;

struct RunningChild(Child);

impl Drop for RunningChild {
    fn drop(&mut self) {
        if matches!(self.0.try_wait(), Ok(None)) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
}

fn terminal() -> (File, File) {
    // ptsname returns shared storage: hold the lock until its slave has been opened.
    static ALLOCATION: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _allocation = ALLOCATION.lock().unwrap();
    unsafe {
        // The child must not inherit its owner's PTY master. Otherwise the
        // terminal remains open when the test process is cancelled and the
        // detached product can survive indefinitely.
        let master = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC);
        assert!(master >= 0, "open PTY master");
        assert_eq!(libc::grantpt(master), 0, "grant PTY");
        assert_eq!(libc::unlockpt(master), 0, "unlock PTY");
        let name = libc::ptsname(master);
        assert!(!name.is_null(), "find PTY slave");
        let slave = libc::open(name, libc::O_RDWR | libc::O_NOCTTY);
        assert!(slave >= 0, "open PTY slave");
        let size = libc::winsize {
            ws_row: 36,
            ws_col: 120,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        assert_eq!(libc::ioctl(slave, libc::TIOCSWINSZ, &size), 0, "size PTY");
        let flags = libc::fcntl(master, libc::F_GETFL);
        assert!(flags >= 0 && libc::fcntl(master, libc::F_SETFL, flags | libc::O_NONBLOCK) >= 0);
        (File::from_raw_fd(master), File::from_raw_fd(slave))
    }
}

fn sample(home: &Path) -> Option<PathBuf> {
    let mut entries = std::fs::read_dir(home.join(".burin/demo-projects")).ok()?;
    let first = entries.next()?.ok()?.path();
    if entries.next().is_some() {
        return None;
    }
    Some(first)
}

fn verifier_outcome(sample: &Path) -> Option<(String, i64)> {
    let db = Connection::open_with_flags(
        sample.join(".harn/session-store.sqlite"),
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    db.query_row(
        "SELECT json_extract(payload_json, '$.transcript_event.metadata.raw_output.data.run_outcome.command_status'), \
                json_extract(payload_json, '$.transcript_event.metadata.raw_output.data.run_outcome.exit_code') \
         FROM session_events WHERE json_extract(payload_json, '$.transcript_event.metadata.tool_name') = 'run' \
           AND json_extract(payload_json, '$.transcript_event.kind') = 'tool_call_update' \
           AND json_type(payload_json, '$.transcript_event.metadata.raw_output.data.run_outcome.exit_code') IS NOT NULL \
         ORDER BY event_id DESC LIMIT 1",
        [],
        |row| Ok((row.get(0)?, row.get(1)?)),
    ).ok()
}

const SAMPLE_BEFORE: &str =
    "# Burin Demo Project\n\nA sample file for Burin's recorded offline example.\n";
const SAMPLE_AFTER: &str =
    "# My first Burin project\n\nA sample file for Burin's recorded offline example.\n";

/// The keyless product in a PTY, driven to the end of the recorded sample turn.
struct SampleTerminal {
    // Fields drop in order: close the PTY first, since a macOS process cannot
    // finish exiting while its unread terminal output has nowhere to go.
    master: File,
    child: RunningChild,
    screen: vt100::Parser,
    output: Vec<u8>,
    sample: PathBuf,
    dirs: [tempfile::TempDir; 3],
}

impl SampleTerminal {
    /// Read whatever the product drew, then return the visible screen.
    fn pump(&mut self) -> String {
        let mut buffer = [0u8; 16_384];
        // Bounded: a spinner redraws forever, so "until empty" can never end.
        for _ in 0..64 {
            match self.master.read(&mut buffer) {
                Ok(0) => break,
                Ok(count) => {
                    self.screen.process(&buffer[..count]);
                    self.output.extend_from_slice(&buffer[..count]);
                }
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => break,
                // Linux: the product is gone. Its exit and last words follow.
                Err(error) if error.raw_os_error() == Some(libc::EIO) => break,
                Err(error) => panic!("read terminal: {error}"),
            }
        }
        if let Some(status) = self.child.0.try_wait().unwrap() {
            panic!("terminal exited: {status}; {}", self.transcript());
        }
        self.screen.screen().contents()
    }

    fn transcript(&self) -> String {
        String::from_utf8_lossy(&self.output).into_owned()
    }

    fn wait_for(&mut self, what: &str, mut done: impl FnMut(&str) -> bool) -> String {
        let deadline = Instant::now() + Duration::from_secs(60);
        while Instant::now() < deadline {
            let visible = self.pump();
            // A Harn that carries the GitHub login grant asks once when a session
            // opens, on a host with `gh`. These cases are not about that answer.
            if visible.contains("Read-only gh commands") {
                self.send(b"\x0e");
            } else if done(&visible) {
                return visible;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        panic!("never saw {what}: {}", self.screen.screen().contents());
    }

    fn send(&mut self, bytes: &[u8]) {
        self.master.write_all(bytes).unwrap();
    }

    fn store(&self) -> Connection {
        Connection::open_with_flags(
            self.sample.join(".harn/session-store.sqlite"),
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .unwrap()
    }

    fn restart_in_session(&mut self, session: &str) {
        self.child.0.kill().unwrap();
        // Close the PTY before waiting, for the reason given on the fields.
        self.master = File::open("/dev/null").unwrap();
        self.child.0.wait().unwrap();
        let script = self.dirs[2].path().join("replies.jsonl");
        let environment = if script.exists() {
            recorded_model(&script).to_vec()
        } else {
            Vec::new()
        };
        let (master, child) = spawn_terminal(
            Terminal::Controlling,
            self.dirs[0].path(),
            &self.sample,
            self.dirs[2].path(),
            &[
                self.sample.as_ref(),
                "--continue".as_ref(),
                session.as_ref(),
            ],
            &environment,
        );
        self.master = master;
        self.child = child;
        self.screen = vt100::Parser::new(36, 120, 0);
        self.output.clear();
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Terminal {
    Controlling,
    NotControlling,
}

fn spawn_terminal(
    kind: Terminal,
    home: &Path,
    project: &Path,
    install: &Path,
    arguments: &[&std::ffi::OsStr],
    environment: &[(&str, &str)],
) -> (File, RunningChild) {
    let executable = PathBuf::from(env!("CARGO_BIN_EXE_burin"));
    let catalog = install.join("provider-catalog.json");
    std::fs::write(
        &catalog,
        include_str!(
            "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
        ),
    )
    .unwrap();
    assert!(
        !executable.with_file_name("harn").exists(),
        "the linked runtime must stand alone"
    );
    let (master, slave) = terminal();
    let mut command = Command::new(executable);
    command
        .current_dir(project)
        .env_clear()
        .env("HOME", home)
        .env("BURIN_HOME", home.join(".burin"))
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_TEST_KEYS_ONLY", "1")
        .env("DO_NOT_TRACK", "1")
        .env("BURIN_PROVIDER_CATALOG", catalog)
        .env("PATH", std::env::var_os("PATH").unwrap_or_default())
        .env("TERM", "xterm-256color")
        .env("COLUMNS", "120")
        .env("LINES", "36")
        .env("OLLAMA_HOST", "http://127.0.0.1:1")
        .env("LOCAL_LLM_BASE_URL", "http://127.0.0.1:1")
        .env("LLAMACPP_BASE_URL", "http://127.0.0.1:1")
        .env("VLLM_BASE_URL", "http://127.0.0.1:1")
        .env("MLX_BASE_URL", "http://127.0.0.1:1")
        .stdin(Stdio::from(slave.try_clone().unwrap()))
        .stdout(Stdio::from(slave.try_clone().unwrap()))
        .stderr(Stdio::from(slave.try_clone().unwrap()));
    command.args(arguments).envs(environment.iter().copied());
    unsafe {
        command.pre_exec(move || {
            #[cfg(target_vendor = "apple")]
            let set_controlling_terminal = libc::TIOCSCTTY.into();
            #[cfg(not(target_vendor = "apple"))]
            let set_controlling_terminal = libc::TIOCSCTTY;
            if libc::setsid() < 0
                || (kind == Terminal::Controlling
                    && libc::ioctl(0, set_controlling_terminal, 0) < 0)
            {
                return Err(std::io::Error::last_os_error());
            }
            // Start the product with hangup ignored, as `nohup` and some
            // supervisors do. Its terminal closing must end it anyway, so no
            // case here passes only because SIGHUP's default action killed it.
            if libc::signal(libc::SIGHUP, libc::SIG_IGN) == libc::SIG_ERR {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let child = RunningChild(command.spawn().expect("start terminal product"));
    drop(slave);
    (master, child)
}

fn start_sample() -> SampleTerminal {
    start_sample_in(Terminal::Controlling)
}

fn start_sample_in(kind: Terminal) -> SampleTerminal {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let install = tempfile::tempdir().unwrap();
    std::fs::create_dir(home.path().join(".burin")).unwrap();
    let (master, child) =
        spawn_terminal(kind, home.path(), project.path(), install.path(), &[], &[]);
    let mut terminal = SampleTerminal {
        child,
        master,
        screen: vt100::Parser::new(36, 120, 0),
        output: Vec::new(),
        sample: PathBuf::new(),
        dirs: [home, project, install],
    };
    terminal.wait_for("the keyless sample input", |visible| {
        visible.contains("Offline demo") && visible.contains("enter: send")
    });
    terminal.sample = sample(terminal.dirs[0].path()).expect("provisioned sample");
    assert_eq!(
        std::fs::read_to_string(terminal.sample.join("README.md")).unwrap(),
        SAMPLE_BEFORE
    );
    terminal
}

/// Start the keyless product, run the recorded sample, and return once its
/// verifier has a measured result and the turn is idle.
fn run_sample(git: bool) -> SampleTerminal {
    let mut terminal = start_sample();
    let deadline = Instant::now() + Duration::from_secs(180);
    let mut submitted = false;
    let mut approved = false;
    let mut measured = None;
    while Instant::now() < deadline {
        let visible = terminal.pump();
        if visible.contains("Task stopped before Burin replied") {
            panic!("sample stopped before its verifier: {visible}");
        }
        if !submitted {
            if git {
                commit_sample(&sample(terminal.dirs[0].path()).expect("provisioned sample"));
            }
            terminal.send(b"\r");
            submitted = true;
        }
        if submitted && !approved && visible.contains("[Ctrl+Y] Allow") {
            // A new card ignores keys for half a second.
            std::thread::sleep(Duration::from_millis(700));
            terminal.send(b"\x19");
            approved = true;
        }
        if approved {
            if let Some(root) = sample(terminal.dirs[0].path()) {
                if let Some(result) = verifier_outcome(&root) {
                    measured = Some((root, result));
                    break;
                }
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(
        submitted && approved,
        "sample and approval must be reached: {}",
        terminal.transcript()
    );
    let (root, (status, exit_code)) = measured.unwrap_or_else(|| {
        panic!(
            "the verifier must return a measured result: {}",
            terminal.transcript()
        )
    });
    assert_eq!((status.as_str(), exit_code), ("succeeded", 0));
    assert_eq!(
        std::fs::read_to_string(root.join("README.md")).unwrap(),
        SAMPLE_AFTER
    );
    terminal.sample = root;
    terminal
}

#[test]
fn closing_the_terminal_owner_ends_the_product() {
    closing_the_terminal_ends_the_product(start_sample());
}

/// The system signals only the programs a terminal controls.
#[test]
fn closing_a_terminal_that_sends_no_signal_ends_the_product() {
    closing_the_terminal_ends_the_product(start_sample_in(Terminal::NotControlling));
}

fn closing_the_terminal_ends_the_product(mut terminal: SampleTerminal) {
    let owner = terminal.child.0.id();
    // Startup draws the first frame before spawning the warm. Keep pumping
    // its terminal until a child exists, so shutdown cannot pass vacuously.
    let mut started = Vec::new();
    terminal.wait_for("a running product child", |_| {
        started = descendants(owner);
        !started.is_empty()
    });
    assert!(
        !started.is_empty(),
        "the product started no child to outlive it"
    );
    // Keep the terminal intact until this point: an assertion panic must
    // close the PTY before RunningChild waits for the macOS process to exit.
    drop(terminal.master);
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if let Some(status) = terminal.child.0.try_wait().unwrap() {
            assert!(
                status.success(),
                "a closed terminal must end in an ordinary quit: {status}"
            );
            let survivors: Vec<u32> = started
                .iter()
                .copied()
                .filter(|&pid| process_alive(pid))
                .collect();
            assert!(
                survivors.is_empty(),
                "the product's children {survivors:?} outlived its terminal (started: {started:?})"
            );
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    panic!("the product kept running after its terminal owner closed");
}

/// Every process below `pid`, read from `pgrep -P` while they still run.
fn descendants(pid: u32) -> Vec<u32> {
    let mut found = Vec::new();
    let mut frontier = vec![pid];
    while let Some(parent) = frontier.pop() {
        let output = Command::new("pgrep")
            .arg("-P")
            .arg(parent.to_string())
            .output()
            .expect("run pgrep");
        for child in String::from_utf8_lossy(&output.stdout)
            .split_whitespace()
            .filter_map(|pid| pid.parse::<u32>().ok())
        {
            found.push(child);
            frontier.push(child);
        }
    }
    found
}

/// Whether `pid` still exists. A zombie counts as gone: it has exited and
/// only waits for its parent to read the status.
fn process_alive(pid: u32) -> bool {
    let Ok(output) = Command::new("ps")
        .args(["-o", "stat=", "-p", &pid.to_string()])
        .output()
    else {
        return false;
    };
    let state = String::from_utf8_lossy(&output.stdout);
    let state = state.trim();
    !state.is_empty() && !state.starts_with('Z')
}

#[test]
fn typing_a_command_replaces_the_keyless_sample_request() {
    let mut terminal = start_sample();
    terminal.send(b"/keys");
    terminal.wait_for("the keys command in the composer", |visible| {
        visible.contains("> /keys")
    });
    let size = libc::winsize {
        ws_row: 24,
        ws_col: 80,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    assert_eq!(
        unsafe { libc::ioctl(terminal.master.as_raw_fd(), libc::TIOCSWINSZ, &size) },
        0,
        "resize PTY"
    );
    terminal.screen.screen_mut().set_size(24, 80);
    terminal.wait_for("the keys command after resizing", |visible| {
        visible.contains("> /keys")
            && visible.lines().any(|line| {
                line.starts_with('╭') && line.ends_with('╮') && line.chars().count() == 80
            })
    });
    assert_eq!(
        std::fs::read_to_string(terminal.sample.join("README.md")).unwrap(),
        SAMPLE_BEFORE,
        "typing a command must not submit the sample"
    );
}

#[test]
fn pasting_a_command_replaces_the_keyless_sample_request() {
    let mut terminal = start_sample();
    terminal.send(b"\x1b[200~/keys\x1b[201~");
    terminal.wait_for("the pasted keys command in the composer", |visible| {
        visible.contains("> /keys")
    });
    assert_eq!(
        std::fs::read_to_string(terminal.sample.join("README.md")).unwrap(),
        SAMPLE_BEFORE,
        "pasting a command must not submit the sample"
    );
}

/// File checkpoints are Git snapshots, so the rewind cases commit the sample.
fn commit_sample(root: &Path) {
    for args in [
        &["init", "-q"][..],
        &["add", "-A"],
        &[
            "-c",
            "user.name=Burin test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-qm",
            "sample",
        ],
    ] {
        let status = Command::new("git")
            .args(args)
            .current_dir(root)
            .status()
            .unwrap();
        assert!(status.success(), "git {args:?}");
    }
}

/// The sample is not a Git repository, so Esc Esc with code says plainly that
/// there is no file checkpoint and leaves the edit alone.
#[test]
fn keyless_terminal_runs_the_bundled_sample_verifier() {
    let mut terminal = run_sample(false);
    rewind_sample(
        &mut terminal,
        0,
        "Files were not restored: this folder is not a Git repository",
    );
    assert_eq!(
        std::fs::read_to_string(terminal.sample.join("README.md")).unwrap(),
        SAMPLE_AFTER
    );
}

/// Esc Esc on the finished sample, pick its one prompt, then pick a scope by
/// its position in the scope picker. Returns the screen once the rewind fork
/// has loaded and the file outcome is on screen.
fn rewind_sample(terminal: &mut SampleTerminal, scope_downs: usize, outcome: &str) -> String {
    terminal.wait_for("the idle finished sample", |screen| {
        screen.contains("The sample file's title changed") && screen.contains(" idle ")
    });
    terminal.send(b"\x1b");
    std::thread::sleep(Duration::from_millis(200));
    terminal.send(b"\x1b");
    terminal.wait_for("the message picker", |screen| {
        screen.contains("Rewind to before a message")
    });
    terminal.send(b"\r");
    terminal.wait_for("the scope picker", |screen| screen.contains("Rewind what?"));
    for _ in 0..scope_downs {
        terminal.send(b"\x1b[B");
        std::thread::sleep(Duration::from_millis(100));
    }
    terminal.send(b"\r");
    terminal.wait_for(outcome, |screen| screen.contains(outcome))
}

/// The sample's user sessions as `(id, parent)`, oldest first.
fn user_sessions(terminal: &SampleTerminal) -> Vec<(String, Option<String>)> {
    let store = terminal.store();
    let mut query = store
        .prepare(
            "SELECT id, parent_session_id FROM sessions \
             WHERE coalesce(session_type, '') != 'subagent' ORDER BY created_at_ms",
        )
        .unwrap();
    query
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

fn edit_calls_in(terminal: &SampleTerminal, session: &str) -> i64 {
    terminal
        .store()
        .query_row(
            "SELECT count(*) FROM session_events WHERE session_id = ?1 \
               AND json_extract(payload_json, '$.transcript_event.metadata.tool_name') = 'edit' \
               AND json_extract(payload_json, '$.transcript_event.kind') = 'tool_call'",
            [session],
            |row| row.get(0),
        )
        .unwrap()
}

/// The fork the rewind created, after checking the original kept its edit.
fn rewind_fork(terminal: &SampleTerminal) -> String {
    let sessions = user_sessions(terminal);
    let [(original, None), (fork, Some(parent))] = sessions.as_slice() else {
        panic!("one original and one rewind fork: {sessions:?}");
    };
    assert_eq!(
        parent, original,
        "the fork names the original as its parent"
    );
    assert!(
        edit_calls_in(terminal, original) > 0,
        "the original conversation keeps the edit it made"
    );
    fork.clone()
}

#[test]
fn esc_esc_rewind_restores_the_sample_file_and_keeps_the_original_branch() {
    let mut terminal = run_sample(true);
    let screen = rewind_sample(&mut terminal, 0, "Files: Restored 1 file: README.md.");
    assert_eq!(
        std::fs::read_to_string(terminal.sample.join("README.md")).unwrap(),
        SAMPLE_BEFORE,
        "the rewound file is back on disk"
    );
    assert!(
        screen.contains("2/2"),
        "the header offers both branches: {screen}"
    );
    let fork = rewind_fork(&terminal);
    assert_eq!(
        edit_calls_in(&terminal, &fork),
        0,
        "the fork starts before the edit"
    );
}

#[test]
fn rewind_restores_a_file_from_a_reloaded_fork() {
    let mut terminal = run_sample(true);
    terminal.wait_for("the idle finished sample", |screen| {
        screen.contains("The sample file's title changed") && screen.contains(" idle ")
    });
    terminal.send(b"/fork rewind-test\r");
    terminal.wait_for("the fork to be created", |screen| {
        screen.contains("Forked conversation")
    });
    let fork = rewind_fork(&terminal);
    assert!(
        edit_calls_in(&terminal, &fork) > 0,
        "the fork contains the original turn"
    );
    terminal.send(b"/sessions\r");
    terminal.wait_for("the saved fork", |screen| {
        screen.contains("Sessions") && screen.contains("1 of 2")
    });
    terminal.send(b"\x1b[B\r");
    terminal.wait_for("the forked conversation", |screen| {
        screen.contains("2/2") && screen.contains(" idle ")
    });
    terminal.restart_in_session(&fork);
    rewind_sample(&mut terminal, 0, "Files: Restored 1 file: README.md.");
    assert_eq!(
        std::fs::read_to_string(terminal.sample.join("README.md")).unwrap(),
        SAMPLE_BEFORE,
        "rewinding a reloaded prompt restores its file"
    );
    let sessions = user_sessions(&terminal);
    assert_eq!(
        sessions.len(),
        3,
        "rewinding creates a second fork: {sessions:?}"
    );
    assert_eq!(sessions[2].1.as_deref(), Some(fork.as_str()));
}

/// Negative control: the same rewind without code leaves the edit on disk, so
/// the restore above is what put the file back.
#[test]
fn conversation_only_rewind_leaves_the_sample_file_edited() {
    let mut terminal = run_sample(true);
    let screen = rewind_sample(&mut terminal, 1, "Rewound to before that message");
    assert!(!screen.contains("Restored 1 file"), "{screen}");
    assert_eq!(
        std::fs::read_to_string(terminal.sample.join("README.md")).unwrap(),
        SAMPLE_AFTER,
        "a conversation-only rewind keeps the file"
    );
    rewind_fork(&terminal);
}

/// Opening a folder reads its Git state for the startup note. Until the person
/// answers the trust question, that must run nothing the folder names.
#[test]
fn opening_a_folder_runs_none_of_its_programs_before_the_trust_question() {
    let project = tempfile::tempdir().unwrap();
    let ran = common::init_repo_naming_programs(project.path());
    let mut undecided = open_folder(project.path(), false, None);
    undecided.wait_for("the trust question", |visible| {
        visible.contains("Trust this folder")
    });
    assert_eq!(ran(), Vec::<String>::new(), "before the question");
    drop(undecided);

    let mut trusted = open_folder(project.path(), true, None);
    trusted.wait_for("the composer", |visible| visible.contains("enter: send"));
    assert!(
        ran().contains(&"ran-fsmonitor".to_string()),
        "a trusted folder keeps its own Git settings: {:?}",
        ran()
    );
}

fn recorded_model(script: &Path) -> [(&str, &str); 3] {
    [
        ("HARN_LLM_PROVIDER", "mock"),
        ("HARN_LLM_MODEL", "recorded-replies"),
        ("BURIN_LLM_MOCK_PATH", script.to_str().unwrap()),
    ]
}

/// Open `project`. `replies` is a recorded model's script, one JSON value per
/// line; with one, edits inside the folder need no approval card.
fn open_folder(project: &Path, trusted: bool, replies: Option<&str>) -> SampleTerminal {
    let dirs = [(); 3].map(|()| tempfile::tempdir().unwrap());
    let burin = dirs[0].path().join(".burin");
    std::fs::create_dir(&burin).unwrap();
    if trusted {
        burin_tui_permissions::permission_policy::record_workspace_trust_at(
            &burin.join("workspace-trust.json"),
            &project.to_string_lossy(),
            burin_tui_permissions::permission_policy::TrustDecision::Trust,
            "2026-01-01T00:00:00Z",
        )
        .unwrap();
    }
    let script = dirs[2].path().join("replies.jsonl");
    let mut environment = vec![
        ("HARN_LLM_PROVIDER", "ollama"),
        ("HARN_LLM_MODEL", "devstral-small-2:24b"),
    ];
    if let Some(replies) = replies {
        std::fs::write(&script, replies).unwrap();
        std::fs::write(
            burin.join("config.json"),
            r#"{"privacy":{"inferenceReach":"localOnly","allowTrainingDiscounts":false},"tui":{"session":{"approvalRung":"auto"}}}"#,
        )
        .unwrap();
        environment = recorded_model(&script).to_vec();
    }
    let (master, child) = spawn_terminal(
        Terminal::Controlling,
        dirs[0].path(),
        project,
        dirs[2].path(),
        &[project.as_ref()],
        &environment,
    );
    SampleTerminal {
        master,
        child,
        screen: vt100::Parser::new(36, 120, 0),
        output: Vec::new(),
        sample: project.to_path_buf(),
        dirs,
    }
}

#[test]
fn a_message_survives_exit_while_git_is_busy_and_retry_answers_it_once() {
    let project = tempfile::tempdir().unwrap();
    std::fs::write(project.path().join("notes.txt"), "A note.").unwrap();
    commit_sample(project.path());
    let replies = r#"{"schemaVersion":1,"strictScopes":false}
{"id":"auxiliary","scope":"default","consume":"sticky","match":"*","text":"{}"}
{"id":"complete","scope":"agent.main","consume":"sticky","match":"*","text":"<user_response>Here is the answer.</user_response><done>##DONE##</done>"}
"#;
    let mut terminal = open_folder(project.path(), true, Some(replies));
    terminal.wait_for("the composer", |visible| visible.contains("enter: send"));
    let checkpoints = project.path().join(".burin/checkpoints");
    std::fs::create_dir_all(&checkpoints).unwrap();
    let lock = File::create(checkpoints.join(".lifecycle.lock")).unwrap();
    lock.lock().unwrap();
    let store = terminal.store();
    let saved = || {
        let query =
            "SELECT count(*) FROM session_events WHERE kind = 'message' AND actor = 'user' \
             AND json_extract(payload_json, '$.transcript_event.text') = 'Explain the note.'";
        store
            .query_row(query, [], |row| row.get::<_, i64>(0))
            .unwrap()
    };
    terminal.send(b"Explain the note.\r");
    let before = terminal.wait_for("the saved message while Git is blocked", |visible| {
        visible.contains("Explain the note.") && saved() == 1
    });
    assert!(!before.contains("Here is the answer."));
    let sessions = user_sessions(&terminal);
    assert_eq!(sessions.len(), 1);
    terminal.restart_in_session(&sessions[0].0);
    drop(lock);
    terminal.wait_for("the unanswered message", |visible| {
        visible.contains("Explain the note.") && visible.contains("/retry")
    });
    terminal.send(b"/retry\r");
    let after = terminal.wait_for("the reply", |visible| {
        visible.contains("Here is the answer.") && visible.contains(" idle ")
    });
    assert_eq!(after.matches("Explain the note.").count(), 1);
    assert_eq!(saved(), 1);
    assert_eq!(user_sessions(&terminal), sessions);
}

/// Let a recorded model make the tool `calls` in `project`, and return once its
/// turn is over.
fn change_files(project: &Path, calls: &[(&str, serde_json::Value)]) -> SampleTerminal {
    let auxiliary =
        r#"{"id":"auxiliary","scope":"default","consume":"sticky","match":"*","text":"{}"}"#;
    let mut replies = format!("{{\"schemaVersion\":1,\"strictScopes\":false}}\n{auxiliary}\n");
    for (index, (tool, arguments)) in calls.iter().enumerate() {
        let reply = serde_json::json!({
            "id": format!("call-{index}"), "scope": "agent.main", "consume": "once", "match": "*",
            "text": "Working.", "tool_calls": [{"name": tool, "arguments": arguments}]
        });
        replies.push_str(&format!("{reply}\n"));
    }
    let complete = serde_json::json!({
        "id": "complete", "scope": "agent.main", "consume": "sticky", "match": "*",
        "text": "<user_response>The edits are made.</user_response><done>##DONE##</done>"
    });
    replies.push_str(&format!("{complete}\n"));
    let mut terminal = open_folder(project, true, Some(&replies));
    terminal.wait_for("the composer", |visible| visible.contains("enter: send"));
    terminal.send(b"Change the files.\r");
    loop {
        let asked = |visible: &str| visible.contains("Allow once");
        let visible = terminal.wait_for("the finished turn", |visible| {
            asked(visible) || visible.contains("The edits are made.") && visible.contains(" idle ")
        });
        if !asked(&visible) {
            return terminal;
        }
        terminal.send(b"\x19");
        terminal.wait_for("the answered question", |visible| !asked(visible));
    }
}

/// Every file under `folder` that holds `text`.
fn files_with(folder: &Path, text: &str, found: &mut Vec<PathBuf>) {
    for entry in std::fs::read_dir(folder).unwrap().flatten() {
        let (path, kind) = (entry.path(), entry.file_type().unwrap());
        if kind.is_dir() {
            files_with(&path, text, found);
        } else if kind.is_file() {
            let bytes = std::fs::read(&path).unwrap_or_default();
            if bytes
                .windows(text.len())
                .any(|part| part == text.as_bytes())
            {
                found.push(path);
            }
        }
    }
}

/// The review shows and takes back what is really in the files: one change of
/// two in the middle of a file, a file edited twice, a new one and a deleted
/// one. A file the person changed afterwards keeps the person's text, and so
/// does one the agent tried and failed to change.
#[test]
fn the_review_takes_back_what_the_agent_changed_in_the_files() {
    use std::os::unix::fs::PermissionsExt;
    const ONLY_IN_FILE: &str = "text-that-only-the-deleted-file-holds";
    let project = tempfile::tempdir().unwrap();
    let at = |name: &str| project.path().join(name);
    let read = |name: &str| std::fs::read_to_string(at(name)).unwrap();
    let lines = |range: std::ops::RangeInclusive<u32>| -> String {
        range.map(|line| format!("line {line}\n")).collect()
    };
    let whole = lines(1..=40) + "no newline at the end";
    for name in [
        "cut.txt",
        "helped.txt",
        "same.txt",
        "touched.txt",
        "twice.txt",
    ] {
        std::fs::write(at(name), &whole).unwrap();
    }
    std::fs::set_permissions(at("twice.txt"), PermissionsExt::from_mode(0o755)).unwrap();
    std::fs::write(at("gone.txt"), format!("first line\r\n{ONLY_IN_FILE}")).unwrap();

    let middle = lines(20..=34);
    let middle_changed = middle
        .replace("line 20\n", "first change\n")
        .replace("line 34\n", "second change\n");
    let patch = |name: &str, old: &str, new: &str| {
        let call = serde_json::json!({
            "action": "exact_patch", "path": name, "old_string": old, "new_string": new
        });
        ("edit", call)
    };
    let create = |name: &str, text: &str| {
        let call = serde_json::json!({"action": "create", "path": name, "content": text});
        ("edit", call)
    };
    let mut terminal = change_files(
        project.path(),
        &[
            patch("cut.txt", &middle, &middle_changed),
            patch("twice.txt", "line 30\n", "changed once\n"),
            patch(
                "twice.txt",
                "line 29\nchanged once\n",
                "line 29\nchanged twice\n",
            ),
            patch("touched.txt", "line 30\n", "changed\n"),
            create("new.txt", "one\ntwo\n"),
            create("same.txt", "refused: the file is there\n"),
            (
                "delete",
                serde_json::json!({"path": "gone.txt", "reason": "not needed"}),
            ),
            (
                "dispatch",
                serde_json::json!({"tasks": [
                    {"task": "Change line 30 of helped.txt.", "targets": ["helped.txt"]}
                ]}),
            ),
            // The helper agent takes this reply.
            patch("helped.txt", "line 30\n", "changed by a helper\n"),
        ],
    );
    assert_eq!(read("cut.txt"), whole.replace(&middle, &middle_changed));
    assert!(read("twice.txt").contains("line 29\nchanged twice\nline 31\n"));
    assert!(read("helped.txt").contains("changed by a helper\n"));
    assert_eq!(read("new.txt"), "one\ntwo\n");
    assert!(!at("gone.txt").exists());
    assert_eq!(read("same.txt"), whole);
    let mut found = Vec::new();
    let own = terminal.dirs.iter().map(|dir| dir.path());
    for folder in own.chain([project.path()]) {
        files_with(folder, ONLY_IN_FILE, &mut found);
    }
    assert!(found.is_empty(), "kept on disk: {found:?}");
    for name in ["same.txt", "touched.txt"] {
        std::fs::write(at(name), "the person's text\n").unwrap();
    }

    terminal.send(b"/review\r");
    terminal.wait_for("the two changes", |visible| {
        visible.contains("cut.txt, hunks: 2")
    });
    terminal.send(b"\x1b[B");
    terminal.send(b" ");
    for name in [
        "gone.txt",
        "helped.txt",
        "new.txt",
        "touched.txt",
        "twice.txt",
    ] {
        terminal.wait_for("the mark", |visible| {
            visible.contains(", ↩ marked for revert")
        });
        terminal.send(b"\x1b[C");
        terminal.wait_for(name, |visible| {
            visible.contains(&format!("{name}, hunks: 1"))
                && !visible.contains(", ↩ marked for revert")
        });
        terminal.send(b" ");
    }
    let screen = terminal.wait_for("the last mark", |visible| {
        visible.contains(", ↩ marked for revert")
    });
    assert!(!screen.contains("same.txt"), "{screen}");
    terminal.send(b"\r");
    terminal.wait_for("the refusal", |visible| {
        visible.contains("touched.txt has changed since. It was left alone.")
            && visible.contains("touched.txt, hunks: 1")
            && !visible.contains("cut.txt, hunks")
    });
    assert_eq!(
        read("cut.txt"),
        whole.replace("line 20\n", "first change\n"),
        "only the marked change goes back"
    );
    assert_eq!(read("helped.txt"), whole);
    assert_eq!(read("twice.txt"), whole);
    let mode = std::fs::metadata(at("twice.txt")).unwrap().permissions();
    assert_eq!(mode.mode() & 0o777, 0o755);
    assert!(!at("new.txt").exists());
    assert_eq!(read("gone.txt"), format!("first line\r\n{ONLY_IN_FILE}"));
    for name in ["same.txt", "touched.txt"] {
        assert_eq!(read(name), "the person's text\n");
    }

    // A reopened chat has no earlier texts to compare, and says so.
    let session = user_sessions(&terminal)[0].0.clone();
    terminal.restart_in_session(&session);
    terminal.wait_for("the reopened chat", |visible| {
        visible.contains("The edits are made.") && visible.contains(" idle ")
    });
    terminal.send(b"/review\r");
    terminal.wait_for("the empty review", |visible| {
        visible.contains("The review covers changes made since this chat was opened.")
            && !visible.contains("touched.txt, hunks")
    });
}
