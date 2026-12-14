//! `unrestricted` actually unconfines, and the default actually confines.
//!
//! # Why this is a live test
//!
//! The claim is about what the OS does to a child process and what environment
//! that child sees. Neither is visible in the policy struct, the rendered
//! profile, or any assertion this crate could make about its own inputs — a
//! test that checked those would prove the request was made, not that it was
//! honoured. So every arm spawns a real child through the production path and
//! read the answer out of the child itself.
//!
//! # The three arms
//!
//! | persisted setting / CLI | Outside-file read | `HOME` / `PYTHONUSERBASE` |
//! |-------------------------|-------------------|---------------------------|
//! | absent / absent         | denied            | preserved                 |
//! | `worktree` / absent     | denied            | preserved                 |
//! | `worktree` / unrestricted | allowed         | preserved                 |
//!
//! Every arm inherits `HARN_HANDLER_SANDBOX=enforce`, so a host with no
//! working OS backend refuses the spawn loudly instead of degrading into a
//! silent "not confined" that would read exactly like the opt-out working.
//! The profile choice is then the only variable between the arms.
//!
//! This test does NOT claim the confined profile resists ambient state. It
//! does not: `worktree` is Harn's `Worktree`, which honors
//! `HARN_HANDLER_SANDBOX`. `handler_sandbox_seatbelt.rs` owns that axis.
//!
//! Harn preserves the operator's `HOME` and `PYTHONUSERBASE` under both
//! profiles. The only variable here is the explicit authority choice: the
//! default denies a read outside the configured roots, while `unrestricted`
//! permits it.
//!
//! # Traps this test is built to avoid
//!
//! * **A vacuous arm.** Each arm's child prints a liveness marker before
//!   reporting anything. An arm whose child never ran fails by name instead of
//!   reading as a clean "not confined".
//! * **Reading the request instead of the result.** The confinement receipt is
//!   produced BY the child, by attempting a read outside every granted root.
//!   Harn's own `sandbox.enforced` flag cannot answer this — it reports whether
//!   a policy is installed, not whether the OS attached to this spawn.
//! * **A same-value comparison.** The arms must differ on the outside-file
//!   read, while both must equal the seeded operator environment.

#![cfg(unix)]

use std::path::Path;
use std::time::Duration;

use burin_tui_engine::{
    await_response, decode_frame, inherited_session_environment, initialize_params,
    session_new_params_with_environment, session_prompt_params, session_set_mode_params,
    AcpClientTransport, BudgetConfig, ChannelTransport, EngineConfig, RenderEvent, Transport,
    BURIN_SANDBOX_CONFIG_ENV,
};
use burin_tui_host::BurinHostResponder;
use serde_json::Value;
use tokio::sync::Mutex;
use tokio::time::{timeout_at, Instant};

#[allow(dead_code)]
mod common;

harn_hostlib::process_guardian_test_fixture!();

use common::EnvGuard;

static ENV_LOCK: Mutex<()> = Mutex::const_new(());
const STARTUP_TIMEOUT: Duration = Duration::from_secs(30);
const PROMPT_TIMEOUT: Duration = Duration::from_secs(120);

const LIVENESS_MARKER: &str = "PROFILE-PROBE-ALIVE";

/// The child reports, from inside itself: that it ran, whether the OS confined
/// it (by trying to read a path outside every granted root), and which HOME and
/// user-site it was handed.
const PROBE_SH: &str = r#"#!/bin/sh
echo "PROFILE-PROBE-ALIVE"
if cat "$1" >/dev/null 2>&1; then
  echo "CONFINED=no"
else
  echo "CONFINED=yes"
fi
echo "HOME=$HOME"
echo "PYTHONUSERBASE=${PYTHONUSERBASE:-<unset>}"
exit 0
"#;

struct Arm {
    label: &'static str,
    alive: bool,
    confined: Option<bool>,
    home: String,
    python_user_base: String,
    stdout: String,
    error: String,
}

/// True when the child never ran because this host has no working OS sandbox
/// backend. Under `enforce` that is a refusal, not a denial, and it must not
/// read as "the confined profile failed to confine".
fn mechanism_unavailable(arm: &Arm) -> bool {
    !arm.alive
        && (arm.error.contains("sandbox setup failed")
            || arm.error.contains("Landlock")
            || arm.error.contains("sandbox-exec")
            // The engine's startup preflight refuses before any child exists.
            || arm.error.contains("cannot provide the confinement"))
}

fn probe_pipeline(probe: &Path, outside_file: &Path, project_root: &str) -> String {
    format!(
        r#"
import {{ command_run }} from "std/command"

fn main(harness: Harness) {{
  const result = try {{
    const out = command_run(
      harness.tools,
      ["{probe}", "{outside_file}"],
      {{cwd: "{project_root}", timeout_ms: 60000}},
    )
    {{stdout: to_string(out?.stdout ?? ""), error: ""}}
  }} catch (probe_error) {{
    {{stdout: "", error: to_string(probe_error)}}
  }}
  const envelope = json_stringify(result)
  harness.runtime.emit_response({{text: envelope}})
  return envelope
}}
"#,
        probe = probe.display(),
        outside_file = outside_file.display(),
        project_root = project_root,
    )
}

#[tokio::test(flavor = "multi_thread")]
async fn unrestricted_allows_the_outside_read_while_both_profiles_preserve_home() {
    let _serialized = ENV_LOCK.lock().await;

    let project_temp = tempfile::TempDir::new().expect("temp project");
    let project_dir = project_temp
        .path()
        .canonicalize()
        .expect("canonicalize project root");
    let project_root = project_dir.to_string_lossy().into_owned();

    let outside_temp = tempfile::TempDir::new().expect("temp outside");
    let outside_dir = outside_temp.path().canonicalize().expect("canonicalize");
    let outside_file = outside_dir.join("outside.txt");
    std::fs::write(&outside_file, "outside\n").expect("outside file");
    let operator_home = outside_dir.join("operator-home");
    let operator_python_user_base = outside_dir.join("operator-python-user-base");
    std::fs::create_dir_all(&operator_home).expect("operator home");
    std::fs::create_dir_all(&operator_python_user_base).expect("operator python user base");
    let operator_home = operator_home.to_string_lossy().into_owned();
    let operator_python_user_base = operator_python_user_base.to_string_lossy().into_owned();

    let probe = project_dir.join("profile-probe.sh");
    std::fs::write(&probe, PROBE_SH).expect("probe");
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&probe, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    }

    let guard = EnvGuard::new(&[
        "HARN_PROJECT_ROOT",
        "HARN_STATE_DIR",
        "BURIN_SKIP_KEYCHAIN",
        "HARN_HANDLER_SANDBOX",
        BURIN_SANDBOX_CONFIG_ENV,
        // The persisted profile is read from `BURIN_HOME`, not
        // `BURIN_TUI_CONFIG_DIR` (that one owns the MCP config). Guarding the
        // wrong name writes a config the loader never opens, and the persisted
        // arm then silently measures the built-in default.
        "BURIN_HOME",
        "HOME",
        "USERPROFILE",
        "PYTHONUSERBASE",
    ]);
    // `system_runtime` alone makes `has_process_confinement()` deterministically
    // true for the confined arm and drops `user_temp`, so the second temp dir is
    // genuinely outside every granted root.
    let sandbox_config = project_dir.join("sandbox.json");
    std::fs::write(
        &sandbox_config,
        r#"{"process":{"presets":["system_runtime"]}}"#,
    )
    .expect("sandbox config");
    guard.set("HARN_PROJECT_ROOT", &project_root);
    guard.set("HARN_STATE_DIR", project_dir.join(".harn"));
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    guard.set("HARN_HANDLER_SANDBOX", "enforce");
    guard.set(BURIN_SANDBOX_CONFIG_ENV, &sandbox_config);
    guard.set("BURIN_HOME", &project_dir);
    guard.set("HOME", &operator_home);
    guard.set("USERPROFILE", &operator_home);
    guard.set("PYTHONUSERBASE", &operator_python_user_base);

    let pipeline_temp = tempfile::TempDir::new().expect("temp pipeline");
    let pipeline_path = pipeline_temp.path().join("profile-probe.harn");
    std::fs::write(
        &pipeline_path,
        probe_pipeline(&probe, &outside_file, &project_root),
    )
    .expect("pipeline");
    let pipeline_path = pipeline_path.to_string_lossy().into_owned();

    let config_path = project_dir.join("config.json");
    let confined = run_arm(
        "default",
        None,
        None,
        &config_path,
        &project_root,
        &pipeline_path,
    )
    .await;
    let persisted = run_arm(
        "persisted-worktree",
        None,
        Some("worktree"),
        &config_path,
        &project_root,
        &pipeline_path,
    )
    .await;
    let opened = run_arm(
        "unrestricted",
        Some("unrestricted"),
        Some("worktree"),
        &config_path,
        &project_root,
        &pipeline_path,
    )
    .await;
    let arms = [&confined, &persisted, &opened];

    // Emit every arm before asserting: the first failing assertion otherwise
    // hides the comparison this test is entirely about.
    for arm in arms {
        eprintln!(
            "[profile] arm={} alive={} confined={:?} home={:?} pythonuserbase={:?} error={:?}",
            arm.label, arm.alive, arm.confined, arm.home, arm.python_user_base, arm.error
        );
    }

    // The confined arms need a working OS backend to have anything to observe.
    // Skipping by name here keeps a Landlock-less host from reading as a
    // product regression, and keeps the skip attributable in the log.
    if mechanism_unavailable(&confined) || mechanism_unavailable(&persisted) {
        eprintln!(
            "[profile] no working OS sandbox backend on this host, so the confined arms \
             cannot reach a live child. default_error={:?} persisted_error={:?}",
            confined.error, persisted.error
        );
        burin_tui_util::test_skip::emit_test_skip(
            "unrestricted_allows_the_outside_read_while_both_profiles_preserve_home",
            "os-sandbox-backend-unavailable",
        );
        return;
    }

    for arm in arms {
        assert!(
            arm.alive,
            "[{}] the child must run and print {LIVENESS_MARKER}; an arm whose child never ran \
             cannot support any reading of the two axes below. stdout={:?}",
            arm.label, arm.stdout
        );
    }

    // ---- axis 1: OS confinement --------------------------------------------
    assert_eq!(
        confined.confined,
        Some(true),
        "[default] the product default must confine the child. stdout={:?}",
        confined.stdout
    );
    assert_eq!(
        persisted.confined,
        Some(true),
        "[persisted-worktree] the persisted confined choice must confine the child. stdout={:?}",
        persisted.stdout
    );
    assert_eq!(
        opened.confined,
        Some(false),
        "[unrestricted] the flag must actually reach the OS confinement decision. stdout={:?}",
        opened.stdout
    );

    // ---- axis 2: the toolchain environment ---------------------------------
    for arm in arms {
        assert_eq!(
            arm.home, operator_home,
            "[{}] Harn must preserve the operator HOME under every profile",
            arm.label
        );
        assert_eq!(
            arm.python_user_base, operator_python_user_base,
            "[{}] Harn must preserve PYTHONUSERBASE under every profile",
            arm.label
        );
    }

    // ---- the arms must DIFFER ----------------------------------------------
    //
    // Without this, two arms that happened to agree would satisfy every
    // assertion above on a host where the flag did nothing at all.
    assert_ne!(
        persisted.confined, opened.confined,
        "the persisted confined policy and explicit opt-out must differ"
    );
    eprintln!("[profile] 3 live arms preserved the environment and resolved typed policy");
}

async fn run_arm(
    label: &'static str,
    cli_profile: Option<&str>,
    persisted_profile: Option<&str>,
    config_path: &Path,
    project_root: &str,
    pipeline_path: &str,
) -> Arm {
    let persisted = persisted_profile.map_or_else(
        || serde_json::json!({}),
        |profile| serde_json::json!({"tui": {"session": {"sandboxProfile": profile}}}),
    );
    std::fs::write(config_path, persisted.to_string()).expect("write persisted product profile");
    // Under `enforce`, a host with no OS sandbox backend now refuses at engine
    // startup rather than at the first spawn. That refusal is this arm's
    // mechanism-unavailable evidence; without routing it here a Landlock-less
    // runner panics on the `expect` before reaching the skip below.
    let config = match EngineConfig::from_process_with_budget_and_sandbox_profile(
        project_root,
        BudgetConfig::default(),
        cli_profile,
    ) {
        Ok(config) => config
            .with_project_root(project_root)
            .without_provider_credentials(),
        Err(error) => {
            return Arm {
                label,
                alive: false,
                confined: None,
                home: String::new(),
                python_user_base: String::new(),
                stdout: String::new(),
                error: error.to_string(),
            }
        }
    };

    let mut transport =
        ChannelTransport::spawn_with_config(Some(pipeline_path.to_string()), config)
            .expect("spawn engine");
    let mut frames = transport.take_frames().expect("frames");
    let responder = BurinHostResponder::new(project_root);

    let init_id = transport
        .request("initialize", initialize_params())
        .expect("initialize request");
    await_response(
        &mut frames,
        &transport,
        &responder,
        init_id,
        STARTUP_TIMEOUT,
    )
    .await
    .expect("initialize response");

    let new_id = transport
        .request(
            "session/new",
            session_new_params_with_environment(project_root, &inherited_session_environment()),
        )
        .expect("session/new request");
    let new_result = await_response(&mut frames, &transport, &responder, new_id, STARTUP_TIMEOUT)
        .await
        .expect("session/new response");
    let session_id = new_result
        .get("sessionId")
        .and_then(Value::as_str)
        .expect("session id")
        .to_string();

    // `code` is the ActAuto mode the headless and eval lanes run in. A fresh
    // session defaults to `ask`, which clamps to read_only and would refuse the
    // spawn for a reason unrelated to the profile.
    let mode_id = transport
        .request(
            "session/set_mode",
            session_set_mode_params(&session_id, "code"),
        )
        .expect("session/set_mode request");
    await_response(
        &mut frames,
        &transport,
        &responder,
        mode_id,
        STARTUP_TIMEOUT,
    )
    .await
    .expect("session/set_mode response");

    let prompt_id = transport
        .request(
            "session/prompt",
            session_prompt_params(&session_id, "run the sandbox profile probe"),
        )
        .expect("session/prompt request");
    let expires_at = Instant::now() + PROMPT_TIMEOUT;
    let mut text = String::new();
    loop {
        let raw = match timeout_at(expires_at, frames.recv()).await {
            Ok(Some(raw)) => raw,
            Ok(None) => panic!("[{label}] frame stream closed before prompt response"),
            Err(_) => panic!("[{label}] timed out waiting for prompt response"),
        };
        match decode_frame(&raw) {
            RenderEvent::HostRequest { id, method, params } => {
                transport
                    .pump_host_request(&responder, id, &method, &params)
                    .expect("host reply");
            }
            RenderEvent::AgentMessageChunk { text: chunk, .. } => text = chunk,
            RenderEvent::Response { id, .. } if id.as_u64() == Some(prompt_id) => break,
            RenderEvent::Error { id, message, .. } if id.as_u64() == Some(prompt_id) => {
                panic!("[{label}] prompt error: {message}")
            }
            RenderEvent::EngineExited { reason } => panic!("[{label}] engine exited: {reason:?}"),
            _ => {}
        }
    }

    let envelope: Value = serde_json::from_str(&text)
        .unwrap_or_else(|error| panic!("[{label}] probe emitted non-JSON: {error}\n{text}"));
    let stdout = envelope["stdout"].as_str().unwrap_or_default().to_string();
    let field = |key: &str| {
        stdout
            .lines()
            .find_map(|line| line.strip_prefix(key))
            .unwrap_or_default()
            .to_string()
    };
    let confined = if stdout.contains("CONFINED=yes") {
        Some(true)
    } else if stdout.contains("CONFINED=no") {
        Some(false)
    } else {
        None
    };
    Arm {
        label,
        alive: stdout.contains(LIVENESS_MARKER),
        confined,
        home: field("HOME="),
        python_user_base: field("PYTHONUSERBASE="),
        stdout,
        error: envelope["error"].as_str().unwrap_or_default().to_string(),
    }
}

/// #9607: exercise the policy-file projection through the live engine and OS.
#[tokio::test(flavor = "multi_thread")]
async fn external_read_root_aliases_reach_builtins_and_confined_children() {
    let _serialized = ENV_LOCK.lock().await;
    let guard = EnvGuard::new(&[
        "HARN_PROJECT_ROOT",
        "HARN_STATE_DIR",
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_HOME",
        "HARN_HANDLER_SANDBOX",
        BURIN_SANDBOX_CONFIG_ENV,
        "BURIN_PERMISSION_POLICY_USER_PATH",
    ]);
    let project = tempfile::tempdir().unwrap();
    let project_root = project.path().canonicalize().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let tmp = tempfile::tempdir_in("/tmp").unwrap();
    let other = tempfile::tempdir().unwrap();
    let other_file = other.path().canonicalize().unwrap().join("ungranted.txt");
    std::fs::write(&other_file, "UNGRANTED-CONTROL").unwrap();
    let policy_file = project_root.join("permission-policy.json");
    let sandbox_file = project_root.join("sandbox.json");
    std::fs::write(
        &sandbox_file,
        r#"{"process":{"presets":["system_runtime"]}}"#,
    )
    .unwrap();
    guard.set("HARN_PROJECT_ROOT", &project_root);
    guard.set("HARN_STATE_DIR", project_root.join(".harn"));
    guard.set("BURIN_HOME", &project_root);
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    guard.set("HARN_HANDLER_SANDBOX", "enforce");
    guard.set(BURIN_SANDBOX_CONFIG_ENV, &sandbox_file);
    guard.set("BURIN_PERMISSION_POLICY_USER_PATH", &policy_file);

    for directory in [&outside, &tmp] {
        let real = directory.path().canonicalize().unwrap();
        std::fs::write(real.join("existing.txt"), "EXTERNAL-READ-OK").unwrap();
        let link = project_root.join("external-alias");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let mut aliases = vec![directory.path().to_path_buf(), real.clone(), link.clone()];
        #[cfg(target_os = "macos")]
        if let Some(public) = real.to_str().unwrap().strip_prefix("/private") {
            aliases.push(public.into());
        }
        aliases.sort();
        aliases.dedup();
        let files: Vec<_> = aliases
            .iter()
            .map(|path| path.join("existing.txt"))
            .collect();
        let paths = serde_json::to_string(&files).unwrap();
        let other_path = serde_json::to_string(&other_file).unwrap();
        let project_path = serde_json::to_string(&project_root).unwrap();
        let control_path = project_root.join("write-control.txt");
        let control_path_json = serde_json::to_string(&control_path).unwrap();
        let source = format!(
            r#"
import {{ command_run }} from "std/command"
fn main(harness: Harness) {{
  harness.fs.write_text({control_path_json}, "BUILTIN-WRITE-OK")
  const inside_write = harness.fs.read_text({control_path_json})
  let results = []
  for path in {paths} {{
    const text = harness.fs.read_text(path)
    const write_refused = try {{ harness.fs.write_text(path + ".new", "forbidden"); false }} catch (_) {{ true }}
    const child = command_run(harness.tools,
      ["/bin/sh", "-c", "cat \"$1\" && if (printf forbidden > \"$1\") 2>/dev/null; then exit 91; fi", "alias-proof", path],
      {{cwd: {project_path}, timeout_ms: 60000}})
    results = results + [{{path: path, text: text, write_refused: write_refused, child: child}}]
  }}
  const outside_read_refused = try {{ harness.fs.read_text({other_path}); false }} catch (_) {{ true }}
  const outside_write_refused = try {{ harness.fs.write_text({other_path}, "forbidden"); false }} catch (_) {{ true }}
  const outside_child = command_run(harness.tools,
    ["/bin/sh", "-c", "echo CHILD-REACHED; printf CHILD-WRITE-OK > \"$2\" || exit 94; if cat \"$1\" 2>/dev/null; then exit 92; fi; if (printf forbidden > \"$1\") 2>/dev/null; then exit 93; fi", "alias-proof", {other_path}, {control_path_json}],
    {{cwd: {project_path}, timeout_ms: 60000}})
  const envelope = json_stringify({{profile: to_string(harness.system.sandbox_active_profile()), results: results,
    inside_write: inside_write, outside_read_refused: outside_read_refused,
    outside_write_refused: outside_write_refused, outside_child: outside_child}})
  harness.runtime.emit_response({{text: envelope}})
  return envelope
}}
"#
        );
        for declared in &aliases {
            std::fs::write(
                &policy_file,
                serde_json::to_string(&serde_json::json!({
                    "version": 1, "rules": [], "external_roots": [declared],
                }))
                .unwrap(),
            )
            .unwrap();
            let config = match EngineConfig::from_process_with_budget(
                &project_root,
                BudgetConfig::default(),
            ) {
                Ok(config) => config.without_provider_credentials(),
                Err(error) => {
                    if error.to_string().contains("cannot provide the confinement") {
                        burin_tui_util::test_skip::emit_test_skip(
                            "external_read_root_aliases_reach_builtins_and_confined_children",
                            "os-sandbox-backend-unavailable",
                        );
                        return;
                    }
                    panic!("engine startup: {error}");
                }
            };
            assert_eq!(
                config.sandbox.external_read_roots,
                vec![real.to_str().unwrap().to_string()]
            );
            let (envelope, _) = common::run_engine_probe_with_responder(
                project_root.to_str().unwrap(),
                &source,
                "probe external root aliases",
                PROMPT_TIMEOUT,
                config,
                &BurinHostResponder::new(project_root.to_str().unwrap()),
                Some("code"),
            )
            .await;
            assert_eq!(envelope["profile"], "os_hardened", "{envelope}");
            assert_eq!(envelope["inside_write"], "BUILTIN-WRITE-OK", "{envelope}");
            assert_eq!(
                std::fs::read_to_string(&control_path).unwrap(),
                "CHILD-WRITE-OK"
            );
            let rows = envelope["results"].as_array().expect("measured alias rows");
            assert_eq!(rows.len(), files.len(), "{envelope}");
            for (row, expected_path) in rows.iter().zip(&files) {
                assert_eq!(row["path"], expected_path.to_str().unwrap(), "{row}");
                assert_eq!(row["text"], "EXTERNAL-READ-OK", "{row}");
                assert_eq!(row["write_refused"], true, "{row}");
                assert_eq!(row["child"]["exit_code"], 0, "{row}");
                assert_eq!(row["child"]["stdout"], "EXTERNAL-READ-OK", "{row}");
            }
            assert_eq!(envelope["outside_read_refused"], true, "{envelope}");
            assert_eq!(envelope["outside_write_refused"], true, "{envelope}");
            assert_eq!(envelope["outside_child"]["exit_code"], 0, "{envelope}");
            assert_eq!(
                envelope["outside_child"]["stdout"], "CHILD-REACHED\n",
                "{envelope}"
            );
            assert_eq!(
                std::fs::read_to_string(real.join("existing.txt")).unwrap(),
                "EXTERNAL-READ-OK"
            );
            assert!(!real.join("existing.txt.new").exists());
            assert_eq!(
                std::fs::read_to_string(&other_file).unwrap(),
                "UNGRANTED-CONTROL"
            );
        }
        std::fs::remove_file(link).unwrap();
    }
}
