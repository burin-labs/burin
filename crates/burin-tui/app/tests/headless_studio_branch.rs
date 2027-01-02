#![cfg(any(target_os = "linux", target_os = "macos"))]

mod common;
#[allow(dead_code)]
#[path = "support/reasoning_provider.rs"]
mod reasoning_provider;

use std::path::Path;
use std::path::PathBuf;

use serde_json::Value;

const FOREGROUND: &str = r#"from pathlib import Path
import sys

assert Path('original-marker').read_text() == 'original canary\n'
if sys.argv[1] == 'run':
    Path('branch-marker').write_text('foreground command ran\n')
    print('STUDIO_FOREGROUND_COMPLETED', flush=True)
else:
    assert sys.argv[1] == 'check'
    assert Path('branch-marker').read_text() == 'foreground command ran\n'
    print('STUDIO_FOREGROUND_GRADED', flush=True)
"#;

#[test]
fn native_branch_projects_the_declared_verifier_binding_before_validation() {
    let _environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let command = "python3 verifier.py";
    let provider = reasoning_provider::Provider::start_with_run(command);
    let project = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    let artifacts = tempfile::tempdir().unwrap();
    std::fs::write(project.path().join("input.txt"), "original canary\n").unwrap();
    std::fs::write(
        project.path().join("verifier.py"),
        "from pathlib import Path\nassert Path('input.txt').read_text() == 'original canary\\n'\nprint('DECLARED_VERIFIER_EXECUTED')\n",
    )
    .unwrap();
    let config = provider.host_config(artifacts.path()).display().to_string();
    let environment = environment(&provider, config, home.path(), project.path(), true);
    let recording = artifacts.path().join("recording");
    let (stdout, code) = common::run_headless_with_env(
        project.path(),
        &[
            "agent",
            "--print-json",
            "--model",
            "groq/openai/gpt-oss-120b",
            "--approve",
            "auto",
            "--trust-workspace",
            "--no-web",
            "--needs-link",
            "false",
            "--timeout",
            common::AGENT_TEST_TIMEOUT_SECONDS,
            "--record-tape",
            recording.to_str().unwrap(),
            "--verify-command",
            command,
            "--task",
            "Run python3 verifier.py exactly once and report its result.",
        ],
        None,
        &environment,
    );
    let baseline: Value = serde_json::from_str(&stdout).unwrap();
    let assert_executed = |report: &Value, code: i32| {
        assert_eq!(code, 0, "{report}");
        assert_eq!(report["session_close"]["status"], "closed", "{report}");
        assert_eq!(report["studio"]["check"]["status"], "passed", "{report}");
        let runs: Vec<_> = report["transcript"]["tool_calls"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|call| call["name"] == "run")
            .collect();
        assert_eq!(
            runs.len(),
            1,
            "the agent must execute the exact declared verifier: {report}"
        );
        assert_eq!(runs[0]["input"]["command"], command, "{report}");
        assert_eq!(
            runs[0]["output"]["data"]["command_status"], "succeeded",
            "{report}"
        );
        assert!(
            runs[0]["output"]
                .to_string()
                .contains("DECLARED_VERIFIER_EXECUTED"),
            "{report}"
        );
    };
    assert_executed(&baseline, code);
    let original_storage = common::file_inventory(workspace(&baseline).parent().unwrap());
    let branch_recording = artifacts.path().join("branch");
    let (stdout, code) = common::run_headless_with_env(
        project.path(),
        &[
            "agent",
            "--print-json",
            "--trust-workspace",
            "--branch-from",
            recording.to_str().unwrap(),
            "--live-after",
            "0",
            "--record-tape",
            branch_recording.to_str().unwrap(),
            "--timeout",
            common::AGENT_TEST_TIMEOUT_SECONDS,
        ],
        None,
        &environment,
    );
    let branch: Value = serde_json::from_str(&stdout).unwrap();
    assert_executed(&branch, code);
    assert_ne!(workspace(&branch), workspace(&baseline));
    assert_eq!(branch["studio"]["branch"]["served_calls"], 0, "{branch}");
    assert!(branch["studio"]["branch"]["live_calls"].as_u64().unwrap() > 0);

    // Taking the first model call from the recording must also bring back the
    // random id drawn right after it.
    let served_recording = artifacts.path().join("served");
    let (stdout, code) = common::run_headless_with_env(
        project.path(),
        &[
            "agent",
            "--print-json",
            "--trust-workspace",
            "--branch-from",
            recording.to_str().unwrap(),
            "--live-after",
            "1",
            "--record-tape",
            served_recording.to_str().unwrap(),
            "--timeout",
            common::AGENT_TEST_TIMEOUT_SECONDS,
        ],
        None,
        &environment,
    );
    let served: Value = serde_json::from_str(&stdout).unwrap();
    let report = &served["studio"]["branch"];
    assert!(report.is_object(), "{served}");
    assert!(report["divergence"].is_null(), "{served}");
    assert_eq!(report["served_calls"], 1, "{served}");
    assert!(report["live_calls"].as_u64().unwrap() > 0, "{served}");
    assert_eq!(
        random_id_after_first_call(&served_recording),
        random_id_after_first_call(&recording)
    );
    assert_executed(&served, code);
    assert_eq!(
        common::file_inventory(workspace(&baseline).parent().unwrap()),
        original_storage
    );
}

/// A recorded run works in its own copy of the project, in Burin's folder. The
/// file tools may use that copy, and the project itself stays as it was.
#[test]
fn a_recorded_run_reads_and_edits_its_own_copy() {
    let _environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let provider = reasoning_provider::Provider::start_with_tools(vec![
        ("look", serde_json::json!({"file": "notes.txt"})),
        (
            "edit",
            serde_json::json!({
                "action": "exact_patch", "path": "notes.txt",
                "old_string": "before\n", "new_string": "after\n",
            }),
        ),
    ]);
    let [project, home, artifacts] = std::array::from_fn(|_| tempfile::tempdir().unwrap());
    let original = project.path().join("notes.txt");
    std::fs::write(&original, "before\n").unwrap();
    let config = provider.host_config(artifacts.path()).display().to_string();
    let recording = artifacts.path().join("recording");
    let (stdout, _) = common::run_headless_with_env(
        project.path(),
        &[
            "agent",
            "--print-json",
            "--model",
            "groq/openai/gpt-oss-120b",
            "--approve",
            "auto",
            "--trust-workspace",
            "--no-web",
            "--needs-link",
            "false",
            "--timeout",
            common::AGENT_TEST_TIMEOUT_SECONDS,
            "--record-tape",
            recording.to_str().unwrap(),
            "--task",
            "Change before to after in notes.txt.",
        ],
        None,
        &environment(&provider, config, home.path(), project.path(), true),
    );
    let report: Value = serde_json::from_str(&stdout).unwrap();
    let calls = report["transcript"]["tool_calls"].as_array().unwrap();
    let looked = calls
        .iter()
        .any(|call| call["name"] == "look" && call["output"].to_string().contains("before"));
    assert!(looked, "{report}");
    let notes = std::fs::read_to_string(workspace(&report).join("notes.txt")).unwrap();
    assert_eq!(notes, "after\n", "{report}");
    assert_eq!(std::fs::read_to_string(original).unwrap(), "before\n");
}

fn environment(
    provider: &reasoning_provider::Provider,
    config: String,
    home: &Path,
    project: &Path,
    trusted: bool,
) -> Vec<(&'static str, String)> {
    let mut environment = common::burin_home_outside(home, project, trusted).to_vec();
    environment.extend([
        ("GROQ_BASE_URL", format!("{}/groq/v1", provider.root())),
        ("HARN_HOST_PROVIDERS_CONFIG", config.clone()),
        ("HARN_PROVIDERS_CONFIG", config),
        ("GROQ_API_KEY", "synthetic-loopback-fixture".into()),
        ("BURIN_CACHE_DISABLE", "1".into()),
    ]);
    environment
}

const GUIDANCE: &str = "Give one self-contained final ";
const EDITED_GUIDANCE: &str = "Give one EDITED-FOR-REPLAY self-contained final ";

fn tape(recording: &Path) -> Vec<Value> {
    std::fs::read_to_string(recording.join("run.tape"))
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}

/// The `--prompt-edits` file the app writes for one edited passage of the
/// agent's own prompt, found in the recording as the app finds it.
fn guidance_edit(recording: &Path) -> Value {
    let records = tape(recording);
    let render = records
        .iter()
        .map(|record| &record["kind"])
        .find(|kind| {
            kind["kind"] == "prompt_render"
                && kind["template_uri"]
                    .as_str()
                    .is_some_and(|uri| uri.ends_with("completion-guidance.harn.prompt"))
        })
        .expect("the recording names the agent's guidance prompt");
    let spans = match render["spans"]["text"].as_str() {
        Some(text) => text.to_owned(),
        None => {
            let name = render["spans"]["content_hash"].as_str().unwrap();
            std::fs::read_to_string(recording.join("run.tape.cas").join(name)).unwrap()
        }
    };
    let spans: Value = serde_json::from_str(&spans).unwrap();
    let span = &spans[0];
    assert_eq!(span["output_end"], GUIDANCE.len(), "{span}");
    serde_json::json!([{
        "template_uri": span["template_uri"],
        "template_revision": span["template_revision"],
        "line": span["template_line"],
        "column": span["template_col"],
        "original": GUIDANCE,
        "replacement": EDITED_GUIDANCE,
        "activation": "origin",
    }])
}

/// Change the recorded commands after the first model call, so that a replay
/// finds no match for its own and stops there.
fn forget_recorded_commands(recording: &Path) {
    let path = recording.join("run.tape");
    let mut lines = tape(recording);
    for call in lines.iter_mut().filter_map(|line| line.get_mut("kind")) {
        if call["tool"] == "process:hostlib_tools_run_command" && call["after_calls"] == 1 {
            call["args_digest"] = "another command".into();
        }
    }
    let lines: Vec<_> = lines.iter().map(Value::to_string).collect();
    std::fs::write(path, lines.join("\n") + "\n").unwrap();
}

/// Record a run and replay it with one edited passage, started as the Mac app
/// starts both: the app passes `--trust-workspace` when the project is trusted
/// at that moment. With `stops`, the replay can't follow the recording.
fn replay_with_an_edit(trusted_then: bool, trusted_now: bool, stops: bool) {
    let _environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let provider = reasoning_provider::Provider::start(false);
    let project = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    let artifacts = tempfile::tempdir().unwrap();
    std::fs::write(project.path().join("README.md"), "A made-up project.\n").unwrap();
    common::init_seed_repo(project.path());
    let config = provider.host_config(artifacts.path()).display().to_string();
    let run = |trusted: bool, arguments: &[&str]| -> Value {
        let environment = environment(
            &provider,
            config.clone(),
            home.path(),
            project.path(),
            trusted,
        );
        let mut all = vec!["--print-json"];
        all.extend(trusted.then_some("--trust-workspace"));
        all.extend(["agent", "--timeout", common::AGENT_TEST_TIMEOUT_SECONDS]);
        all.extend(arguments);
        let (stdout, _) = common::run_headless_with_env(project.path(), &all, None, &environment);
        serde_json::from_str(&stdout).unwrap_or_else(|error| panic!("{error}: {stdout}"))
    };
    let commands_after_first_call = |recording: &Path| {
        tape(recording)
            .iter()
            .filter(|record| {
                record["kind"]["tool"] == "process:hostlib_tools_run_command"
                    && record["kind"]["after_calls"] == 1
            })
            .count()
    };

    let recording = artifacts.path().join("recording");
    let baseline = run(
        trusted_then,
        &[
            "--model",
            "groq/openai/gpt-oss-120b",
            "--no-web",
            "--record-tape",
            recording.to_str().unwrap(),
            "--task",
            "What does the README say? Answer in one line.",
        ],
    );
    assert!(
        commands_after_first_call(&recording) > 0,
        "the replay must have a recorded command to match: {baseline}"
    );
    let edits = artifacts.path().join("edits.json");
    std::fs::write(&edits, guidance_edit(&recording).to_string()).unwrap();
    if stops {
        forget_recorded_commands(&recording);
    }
    let recorded_requests = provider.requests().len();

    let replay = artifacts.path().join("replay");
    run(
        trusted_now,
        &[
            "--branch-from",
            recording.to_str().unwrap(),
            "--prompt-edits",
            edits.to_str().unwrap(),
            "--record-tape",
            replay.to_str().unwrap(),
        ],
    );
    // What the app reads. A replay that stopped has it too, its report doesn't.
    let studio = &json(&replay.join("studio-result.json"));
    let divergence = &studio["branch"]["divergence"];
    let refusal = &studio["replay_refusal"];
    if stops {
        assert!(divergence.is_object(), "{studio}");
    }
    if trusted_then && !trusted_now {
        // The limits are back, so a command may no longer match. Then it says why.
        if !divergence.is_null() {
            let message = refusal["message"].as_str().unwrap();
            assert!(message.contains("isn't now"), "{studio}");
            assert_eq!(refusal["diagnostic"], divergence["detail"], "{studio}");
        }
    } else if stops {
        assert!(refusal.is_null(), "{studio}");
    } else {
        assert!(divergence.is_null(), "{studio}");
        assert!(refusal.is_null(), "{studio}");
        assert_eq!(studio["branch"]["served_calls"], 1, "{studio}");
        assert!(studio["branch"]["served_tool_calls"].as_u64().unwrap() > 0);
        let requests = provider.requests();
        let (recorded, live) = requests.split_at(recorded_requests);
        let edited = |request: &Value| request.to_string().contains(EDITED_GUIDANCE);
        assert!(!recorded.iter().any(edited));
        assert!(
            live.iter().any(edited),
            "no model request carried the edited text: {studio}"
        );
    }

    // Both copies follow the Burin home that is set.
    let seeds = home.path().join("burin-home/studio/seeds");
    let seeds = seeds.canonicalize().unwrap();
    for run in [&baseline["studio"], studio] {
        let copy = Path::new(run["workspace"].as_str().unwrap());
        assert!(copy.starts_with(&seeds), "{run}");
    }
    assert!(!home.path().join(".burin/studio").exists());
}

#[test]
fn a_trusted_project_replays_with_an_edited_prompt() {
    replay_with_an_edit(true, true, false);
}

#[test]
fn an_untrusted_project_replays_with_an_edited_prompt() {
    replay_with_an_edit(false, false, false);
}

#[test]
fn a_replay_after_trust_was_taken_away_goes_through_or_says_why() {
    replay_with_an_edit(true, false, false);
}

#[test]
fn a_stopped_replay_blames_trust_only_when_it_was_taken_away() {
    replay_with_an_edit(true, false, true);
    replay_with_an_edit(true, true, true);
}

/// The checkout with pipelines that do not tell the app about an edit, as they
/// were before the review read the files. Returns the pipelines.
fn pipelines_without_review_calls(copy: &Path) -> PathBuf {
    use std::os::unix::fs::symlink;
    let bundled = common::bundled_pipelines_dir();
    let resources = bundled.parent().unwrap();
    let checkout = resources.ancestors().nth(3).unwrap();
    for name in ["harn.toml", "harn.lock", ".harn"] {
        symlink(checkout.join(name), copy.join(name)).unwrap();
    }
    let copied_resources = copy.join(resources.strip_prefix(checkout).unwrap());
    std::fs::create_dir_all(&copied_resources).unwrap();
    for entry in std::fs::read_dir(resources).unwrap() {
        let entry = entry.unwrap();
        if entry.path() != bundled {
            symlink(entry.path(), copied_resources.join(entry.file_name())).unwrap();
        }
    }
    let pipelines = copied_resources.join("pipelines");
    let copied = std::process::Command::new("cp")
        .arg("-R")
        .args([&bundled, &pipelines])
        .status()
        .unwrap();
    assert!(copied.success());
    let workspace = pipelines.join("lib/host/workspace.harn");
    let now = std::fs::read_to_string(&workspace).unwrap();
    let call = "    harness.workspace.keep_for_review({path: path, written: written})\n";
    assert_eq!(now.matches(call).count(), 1);
    std::fs::write(&workspace, now.replace(call, "    nil\n")).unwrap();
    pipelines
}

/// A recording of an edit made before Burin told the app about each edit still
/// replays, with the edit in its file.
#[test]
fn a_recorded_edit_from_before_the_review_calls_still_replays() {
    let _environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let provider = reasoning_provider::Provider::start_with_tools(vec![(
        "edit",
        serde_json::json!({
            "action": "exact_patch", "path": "notes.txt",
            "old_string": "before\n", "new_string": "after\n",
        }),
    )]);
    let [project, home, artifacts, resources] =
        std::array::from_fn(|_| tempfile::tempdir().unwrap());
    std::fs::write(project.path().join("notes.txt"), "before\n").unwrap();
    let config = provider.host_config(artifacts.path()).display().to_string();
    let now = environment(&provider, config, home.path(), project.path(), true);
    let mut then = now.clone();
    let old_pipelines = pipelines_without_review_calls(resources.path());
    then.push(("BURIN_PIPELINE_DIR", old_pipelines.display().to_string()));
    let run = |environment: &[(&'static str, String)], arguments: &[&str]| -> Value {
        let mut all = vec!["agent", "--print-json", "--trust-workspace"];
        all.extend(["--timeout", common::AGENT_TEST_TIMEOUT_SECONDS]);
        all.extend(arguments);
        let (stdout, _) = common::run_headless_with_env(project.path(), &all, None, environment);
        serde_json::from_str(&stdout).unwrap_or_else(|error| panic!("{error}: {stdout}"))
    };

    let recording = artifacts.path().join("recording");
    let recorded = run(
        &then,
        &[
            "--model",
            "groq/openai/gpt-oss-120b",
            "--approve",
            "auto",
            "--no-web",
            "--needs-link",
            "false",
            "--record-tape",
            recording.to_str().unwrap(),
            "--task",
            "Change before to after in notes.txt.",
        ],
    );
    let notes =
        |report: &Value| std::fs::read_to_string(workspace(report).join("notes.txt")).unwrap();
    assert_eq!(notes(&recorded), "after\n", "{recorded}");
    let records = tape(&recording);
    let edit = records
        .iter()
        .map(|record| &record["kind"])
        .find(|kind| kind["tool"] == "edit")
        .expect("the recording holds the edit");
    let served_calls = edit["after_calls"].as_u64().unwrap();
    assert!(served_calls >= 2, "{edit}");

    let replay = artifacts.path().join("replay");
    let replayed = run(
        &now,
        &[
            "--branch-from",
            recording.to_str().unwrap(),
            "--live-after",
            &served_calls.to_string(),
            "--record-tape",
            replay.to_str().unwrap(),
        ],
    );
    let report = &replayed["studio"]["branch"];
    assert!(report.is_object(), "{replayed}");
    assert!(report["divergence"].is_null(), "{replayed}");
    assert_eq!(report["served_calls"], served_calls, "{replayed}");
    assert!(
        report["served_tool_calls"].as_u64().unwrap() > 0,
        "{replayed}"
    );
    assert_ne!(workspace(&replayed), workspace(&recorded));
    assert_eq!(notes(&replayed), "after\n", "{replayed}");
}

fn random_id_after_first_call(recording: &Path) -> String {
    std::fs::read_to_string(recording.join("run.tape"))
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).unwrap())
        .find(|record| {
            record["kind"]["after_calls"] == 1
                && record["kind"]["key"]
                    .as_str()
                    .is_some_and(|key| key.starts_with("Random.uuid:"))
        })
        .expect("the run reads a random id after its first model call")["kind"]["value"]["text"]
        .as_str()
        .unwrap()
        .to_owned()
}

fn json(path: &Path) -> Value {
    serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap()
}

fn workspace(report: &Value) -> PathBuf {
    PathBuf::from(report["studio"]["workspace"].as_str().unwrap())
}

fn assert_foreground_completed(report: &Value) {
    assert_eq!(report["session_close"]["status"], "closed", "{report}");
    assert_eq!(report["studio"]["check"]["status"], "passed", "{report}");
    let calls = report["transcript"]["tool_calls"].as_array().unwrap();
    let runs: Vec<_> = calls.iter().filter(|call| call["name"] == "run").collect();
    assert_eq!(runs.len(), 1, "{report}");
    assert!(runs[0]["input"]["background"].is_null());
    assert!(runs[0]["input"]["background_after_ms"].is_null());
    assert_eq!(
        runs[0]["output"]["data"]["run_outcome"]["command_status"], "succeeded",
        "the normal automatic handoff must preserve a finished foreground command: {report}"
    );
    assert!(
        runs[0]["output"]
            .to_string()
            .contains("STUDIO_FOREGROUND_COMPLETED"),
        "{report}"
    );
    assert_eq!(
        std::fs::read_to_string(workspace(report).join("branch-marker")).unwrap(),
        "foreground command ran\n"
    );
}

fn preview_state(
    root: &Path,
) -> (
    std::collections::BTreeMap<PathBuf, common::FileSnapshot>,
    std::collections::BTreeMap<PathBuf, Value>,
) {
    use std::os::unix::fs::MetadataExt;

    let mut metadata = std::collections::BTreeMap::new();
    let mut pending = vec![root.to_path_buf()];
    while let Some(path) = pending.pop() {
        let entry = std::fs::symlink_metadata(&path).unwrap();
        metadata.insert(
            path.strip_prefix(root).unwrap().to_path_buf(),
            serde_json::json!({
                "device": entry.dev(), "inode": entry.ino(), "mode": entry.mode(),
                "size": entry.size(), "mtime": [entry.mtime(), entry.mtime_nsec()],
                "ctime": [entry.ctime(), entry.ctime_nsec()],
            }),
        );
        if entry.is_dir() {
            pending.extend(
                std::fs::read_dir(path)
                    .unwrap()
                    .map(|entry| entry.unwrap().path()),
            );
        }
    }
    (common::file_inventory(root), metadata)
}

fn assert_preview_is_read_only_under_a_real_lease(
    project: &Path,
    recording: &Path,
    storage: &Path,
    artifacts: &Path,
    environment: &[(&str, String)],
    provider: &reasoning_provider::Provider,
) {
    use std::io::{BufRead, BufReader};
    use std::process::{Child, Command, Stdio};

    struct LeaseHolder(Child);
    impl Drop for LeaseHolder {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    assert_eq!(
        std::fs::read_to_string(storage.join("workspace/branch-marker")).unwrap(),
        "foreground command ran\n"
    );
    assert!(!storage.join("seed/branch-marker").exists());
    let requests_before = provider.requests().len();
    assert!(
        requests_before > 0,
        "a working provider must calibrate the no-call assertion"
    );
    let pool = || {
        std::fs::read_dir(storage.parent().unwrap())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect::<std::collections::BTreeSet<_>>()
    };
    let pool_before = pool();
    let roots = [project, recording, storage];
    let before = roots.map(preview_state);
    let mut held = LeaseHolder(Command::new("python3")
        .args(["-I", "-u", "-c", "import fcntl, sys\nwith open(sys.argv[1], 'rb') as lease:\n fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)\n print('STUDIO_LEASE_HELD', flush=True)\n sys.stdin.readline()\n"])
        .arg(storage.join("workspace.lease"))
        .stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap());
    let mut ready = String::new();
    BufReader::new(held.0.stdout.take().unwrap())
        .read_line(&mut ready)
        .unwrap();
    assert_eq!(ready, "STUDIO_LEASE_HELD\n");
    assert!(held.0.try_wait().unwrap().is_none());
    let prospective = artifacts.join("preview-must-not-create-this-run");
    let (stdout, code) = common::run_headless_with_env(
        project,
        &[
            "--print-json",
            "agent",
            "--trust-workspace",
            "--dry-run",
            "--branch-from",
            recording.to_str().unwrap(),
            "--live-after",
            "0",
            "--record-tape",
            prospective.to_str().unwrap(),
            "--timeout",
            "30",
        ],
        None,
        environment,
    );
    let preview: Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(code, 0, "{preview}");
    assert_eq!(
        preview["schema"], "burin.studio_branch_plan.v1",
        "{preview}"
    );
    assert_eq!(preview["planned"]["live_after_calls"], 0, "{preview}");
    assert!(!prospective.exists());
    assert_eq!(
        roots.map(preview_state),
        before,
        "preview changed fixture state"
    );
    assert_eq!(
        pool(),
        pool_before,
        "preview changed the retained workspace pool"
    );
    let (stdout, code) = common::run_headless_with_env(
        project,
        &[
            "--print-json",
            "agent",
            "--trust-workspace",
            "--branch-from",
            recording.to_str().unwrap(),
            "--live-after",
            "0",
            "--max-spend-usd",
            "0.000001",
            "--timeout",
            "30",
        ],
        None,
        environment,
    );
    assert_ne!(
        code, 0,
        "the ordinary branch ignored the held lease: {stdout}"
    );
    assert!(
        stdout.contains("already in use") && stdout.contains(storage.to_str().unwrap()),
        "the native branch did not observe this lease: {stdout}"
    );
    assert_eq!(
        provider.requests().len(),
        requests_before,
        "preview or refused branch called a provider"
    );
    assert_eq!(
        roots.map(preview_state),
        before,
        "the refused branch changed its source"
    );
    assert_eq!(pool(), pool_before);
    assert!(held.0.try_wait().unwrap().is_none());
}

#[test]
fn native_branches_keep_foreground_results_in_distinct_workspaces() {
    let _environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let provider = reasoning_provider::Provider::start_with_run("python3 foreground.py run");
    let project = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    let artifacts = tempfile::tempdir().unwrap();
    std::fs::write(project.path().join("foreground.py"), FOREGROUND).unwrap();
    std::fs::write(project.path().join("original-marker"), "original canary\n").unwrap();
    let config = provider
        .host_config(artifacts.path())
        .to_string_lossy()
        .into_owned();
    let environment = environment(&provider, config, home.path(), project.path(), true);
    let recording = artifacts.path().join("recording");
    let (stdout, code) = common::run_headless_with_env(
        project.path(),
        &[
            "--print-json",
            "agent",
            "--model",
            "groq/openai/gpt-oss-120b",
            "--approve",
            "auto",
            "--trust-workspace",
            "--no-web",
            "--needs-link",
            "false",
            "--timeout",
            common::AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--record-tape",
            recording.to_str().unwrap(),
            "--verify-command",
            "python3 foreground.py check",
            "--task",
            "Run python3 foreground.py run once, then report its result.",
        ],
        None,
        &environment,
    );
    let baseline: Value = serde_json::from_str(&stdout).expect("native recording envelope");
    assert_eq!(code, 0, "{baseline}");
    assert_foreground_completed(&baseline);
    assert_eq!(
        baseline["studio"]["check_before"]["status"], "failed",
        "{baseline}"
    );
    let baseline_workspace = workspace(&baseline);
    let baseline_storage = baseline_workspace.parent().unwrap().to_path_buf();
    assert!(!baseline_storage.join("seed/branch-marker").exists());
    assert_preview_is_read_only_under_a_real_lease(
        project.path(),
        &recording,
        &baseline_storage,
        artifacts.path(),
        &environment,
        &provider,
    );
    let original_tape = common::file_inventory(&recording);
    let original_storage = common::file_inventory(&baseline_storage);
    let mut retained = vec![baseline_workspace];

    for generation in 1..=2 {
        let parent = if generation == 1 {
            recording.clone()
        } else {
            artifacts.path().join(format!("branch-{}", generation - 1))
        };
        let parent_recipe = json(&parent.join("studio-run.json"));
        let parent_storage =
            Path::new(parent_recipe["workspace"]["storage_root"].as_str().unwrap());
        let parent_tape_before = common::file_inventory(&parent);
        let parent_storage_before = common::file_inventory(parent_storage);
        let destination = artifacts.path().join(format!("branch-{generation}"));
        let (stdout, code) = common::run_headless_with_env(
            project.path(),
            &[
                "--print-json",
                "agent",
                "--trust-workspace",
                "--branch-from",
                parent.to_str().unwrap(),
                "--live-after",
                "0",
                "--record-tape",
                destination.to_str().unwrap(),
                "--timeout",
                common::AGENT_TEST_TIMEOUT_SECONDS,
                "--inactivity-timeout",
                common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            ],
            None,
            &environment,
        );
        let branch: Value = serde_json::from_str(&stdout).expect("native branch envelope");
        assert_eq!(code, 0, "{branch}");
        assert_foreground_completed(&branch);
        assert_eq!(branch["studio"]["branch"]["served_calls"], 0, "{branch}");
        assert!(branch["studio"]["branch"]["live_calls"].as_u64().unwrap() > 0);
        let root = workspace(&branch);
        assert!(
            !retained.contains(&root),
            "a descendant reused an ancestor workspace"
        );
        let recipe = json(&destination.join("studio-run.json"));
        let storage = Path::new(recipe["workspace"]["storage_root"].as_str().unwrap());
        assert_eq!(storage.join("workspace"), root);
        assert!(!storage.join("seed/branch-marker").exists());
        retained.push(root);
        assert_eq!(common::file_inventory(&parent), parent_tape_before);
        assert_eq!(
            common::file_inventory(parent_storage),
            parent_storage_before
        );
        assert_eq!(common::file_inventory(&recording), original_tape);
        assert_eq!(common::file_inventory(&baseline_storage), original_storage);
        assert!(!project.path().join("branch-marker").exists());
        assert_eq!(
            std::fs::read_to_string(project.path().join("original-marker")).unwrap(),
            "original canary\n"
        );
    }
    assert!(
        provider.requests().len() >= 3,
        "the positive recording never reached the provider"
    );
}
