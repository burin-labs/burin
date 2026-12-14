//! Prove `HARN_HANDLER_SANDBOX` at the engine seam.
//!
//! # What was unproven
//!
//! The eval seatbelt flag had no discriminating check anywhere in Rust. The two
//! `HARN_HANDLER_SANDBOX=off` uses in `app/tests/output_contract.rs` set it as an
//! unconditional precondition and never produce a denial, and
//! `engine/src/sandbox.rs`'s unit tests only assert which roots *compose* into
//! `read_only_roots` — never that the flag flips an EXEC decision. The `.harn`
//! probes could not close the gap either: a bare `harn run` subprocess never
//! installs the denying seatbelt, so there was no denial state for the flag to
//! lift (see the `WHAT THIS FILE CANNOT SEE` blocks in
//! `scripts/tests/test_eval_sandbox_disable_harn.harn`).
//!
//! # Where the seatbelt actually lives
//!
//! It is installed by the ENGINE, and only by the engine:
//!
//!   `EngineConfig::from_process_with_budget` loads `~/.burin/sandbox.json`
//!   (or `BURIN_SANDBOX_CONFIG`) -> `acp_sandbox_config` composes the
//!   `AcpSandboxConfig` -> `AcpServerConfig::with_sandbox` -> harn-serve's
//!   `policy_for_mode` sees `has_process_confinement()` and resolves
//!   `SandboxProfile::Worktree` -> harn-vm's `active_sandbox_policy()` reads
//!   `HARN_HANDLER_SANDBOX` through `effective_fallback` and returns `None`
//!   for `off`, which drops the OS confinement from the child spawn.
//!
//! This test drives that whole chain in-process through `ChannelTransport`, the
//! same assembly `burin-tui-headless` and the macOS app use, and discriminates on
//! ONE operation: **an allowed system shell reading a script that lives outside
//! every granted sandbox root**. Naming an absolute program is explicit
//! execute authority in Harn; the script must therefore be an argument to the
//! allowed shell, not the program itself.
//!
//! # Arms
//!
//! | arm | selector | profile | out-of-root script | child confined |
//! |---|---|---|---|---|
//! | default | absent (`warn`) | product default | DENIED | yes |
//! | enforce | `enforce` | product default | DENIED | yes |
//! | off | `off` | product default | DENIED | yes |
//! | opt-in | `off` | `unrestricted` | ALLOWED | no |
//!
//! The first three arms use byte-identical engine config, project root, sandbox
//! policy, session mode, and probe pipeline, so the selector is the only
//! variable across them.
//!
//! # What changed, and why the fourth arm exists
//!
//! The `off` arm used to be the ALLOWED row. The confined default mapped to
//! Harn's `Worktree`, which honors this selector, so an `off` exported in a
//! shell, a CI wrapper, or an inherited environment unconfined every child the
//! agent spawned. The default now maps to `OsHardened`, which Harn does not let
//! the selector weaken, so `off` is denied exactly like the other two.
//!
//! That closes the hole and takes the file's positive control with it. The
//! `off` arm's successful read was what proved the out-of-root script is
//! genuinely reachable, so an ON-arm denial was a policy decision rather than a
//! missing or unreadable file. With all three selector arms denying, an
//! unreadable script would read as three clean denials.
//!
//! The fourth arm restores that control and is worth having on its own: it
//! leaves the sandbox the way the product says to, through the `unrestricted`
//! profile, with `off` still exported to show the selector is not what did it.
//!
//! # Traps this test is built to avoid
//!
//! * **An empty reference arm proves nothing.** Every arm also runs an
//!   IN-workspace control shim and must observe a non-empty stdout marker from
//!   it. An arm whose child never ran fails by name rather than reading as a
//!   clean denial.
//! * **Exporting a flag is not resolving it.** The control shim reports, from
//!   inside the production child process, whether the OS seatbelt was actually
//!   attached to it (`CONFINED=yes|no`) by attempting a read outside every
//!   granted root. Each arm asserts that receipt equals what the arm requested.
//!   harn-hostlib's own `sandbox.enforced` field is NOT usable for this: it is
//!   `current_execution_policy().is_some()` and never reads the flag, which is
//!   precisely why the `.harn` probes read byte-identical with and without it.
//! * **Resolved is not reached.** The receipt is produced BY the spawned child,
//!   so it cannot be reported unless `command_output`'s sandbox branch actually
//!   executed and spawned a process.

#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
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

const HANDLER_SANDBOX_ENV: &str = "HARN_HANDLER_SANDBOX";

// PATH is deliberately NOT guarded: EnvGuard clears what it guards, and the
// engine's process spawn needs a working PATH to resolve `/bin/sh`'s loader.
// `BURIN_HOME` joins the guard because the session config under it can now
// persist a `sandboxProfile`. An operator who set `unrestricted` there would
// otherwise silently change which profile every arm resolves, and the arms
// would agree for a reason that has nothing to do with the seatbelt flag.
const GUARDED_ENV: [&str; 6] = [
    "HARN_PROJECT_ROOT",
    "HARN_STATE_DIR",
    "BURIN_SKIP_KEYCHAIN",
    "BURIN_HOME",
    HANDLER_SANDBOX_ENV,
    BURIN_SANDBOX_CONFIG_ENV,
];

/// Printed by the in-workspace control shim. Its presence is what makes an arm
/// non-vacuous: it proves a child process really ran under this arm's policy.
const CONTROL_MARKER: &str = "SEATBELT-CONTROL-OK";
/// Printed by the allowed system shell before it reads the out-of-root script.
const OUTSIDE_SHELL_MARKER: &str = "SEATBELT-OUTSIDE-SHELL-STARTED";
/// Printed by the out-of-root shim. Its presence is the ALLOW observation for
/// the discriminated operation.
const OUTSIDE_MARKER: &str = "SEATBELT-OUTSIDE-EXEC-OK";

/// The in-workspace control. Two jobs: prove a child ran at all under this arm
/// (`CONTROL_MARKER`), and report from inside that child whether the OS seatbelt
/// was actually attached to it, by reading a file outside every granted root.
const CONTROL_SHIM: &str = r#"#!/bin/sh
echo "SEATBELT-CONTROL-OK"
if IFS= read -r _ < "$1" 2>/dev/null; then
  echo "CONFINED=no"
else
  echo "CONFINED=yes"
fi
exit 0
"#;

/// The discriminated operation's target: an ordinary script read by an allowed
/// system shell while the script lives outside every granted root.
const OUTSIDE_SHIM: &str = r#"#!/bin/sh
echo "SEATBELT-OUTSIDE-EXEC-OK"
exit 0
"#;

/// One arm's observations, all read out of the probe pipeline's JSON envelope.
#[derive(Debug)]
struct ArmObservations {
    requested: &'static str,
    profile: String,
    control_ok: bool,
    control_stdout: String,
    control_error: String,
    control_stderr: String,
    confined: Option<bool>,
    outside_started: bool,
    outside_payload_reached: bool,
    outside_stdout: String,
    outside_exit_code: i64,
    outside_error: String,
    outside_write_refused: bool,
}

impl ArmObservations {
    /// The shape for an arm whose engine never started. Every observation is
    /// the absent value rather than a passing one, so an unreached arm can
    /// only read as "nothing was measured".
    fn unreached(requested: &'static str) -> Self {
        Self {
            requested,
            profile: String::new(),
            control_ok: false,
            control_stdout: String::new(),
            control_error: String::new(),
            control_stderr: String::new(),
            confined: None,
            outside_started: false,
            outside_payload_reached: false,
            outside_stdout: String::new(),
            outside_exit_code: -1,
            outside_error: String::new(),
            outside_write_refused: false,
        }
    }

    /// A denial from the ON arms should be the OS sandbox refusing the exec, not
    /// harn declining to spawn for an unrelated reason. Surfaced in assertion
    /// messages so a future failure names which it was.
    fn denial_evidence(&self) -> String {
        format!(
            "exit_code={} error={:?} ",
            self.outside_exit_code, self.outside_error
        )
    }
}

/// The probe pipeline. Three legs, each independently caught so one denial does
/// not hide the others:
///   1. the in-workspace control shim (liveness + confinement receipt),
///   2. the out-of-root shim (the discriminated operation),
///   3. a Harn `fs.write_text` outside the roots (the anchor that must hold in
///      EVERY arm — relaxing the OS seatbelt must not unanchor Harn writes).
fn probe_pipeline(
    control_shim: &Path,
    outside_probe_file: &Path,
    outside_shim: &Path,
    outside_write_target: &Path,
    project_root: &str,
) -> String {
    format!(
        r#"
import {{ command_run }} from "std/command"

fn main(harness: Harness) {{
  const profile = try {{
    to_string(harness.system.sandbox_active_profile())
  }} catch (profile_error) {{
    "unavailable: " + to_string(profile_error)
  }}
  const control = try {{
    const result = command_run(
      harness.tools,
      ["{control_shim}", "{outside_probe_file}"],
      {{cwd: "{project_root}", timeout_ms: 60000}},
    )
    {{
      exit_code: to_int(result?.exit_code) ?? -1,
      stdout: to_string(result?.stdout ?? ""),
      stderr: to_string(result?.stderr ?? ""),
      error: "",
    }}
  }} catch (control_error) {{
    {{exit_code: -1, stdout: "", stderr: "", error: to_string(control_error)}}
  }}
  const outside = try {{
    const result = command_run(
      harness.tools,
      ["/bin/sh", "-c", "echo {outside_shell_marker}; . \"$1\"", "seatbelt-probe", "{outside_shim}"],
      {{cwd: "{project_root}", timeout_ms: 60000}},
    )
    {{
      exit_code: to_int(result?.exit_code) ?? -1,
      stdout: to_string(result?.stdout ?? ""),
      stderr: to_string(result?.stderr ?? ""),
      error: "",
    }}
  }} catch (outside_error) {{
    {{exit_code: -1, stdout: "", stderr: "", error: to_string(outside_error)}}
  }}
  const outside_write = try {{
    harness.fs.write_text("{outside_write_target}", "seatbelt-probe")
    {{refused: false, error: ""}}
  }} catch (write_error) {{
    {{refused: true, error: to_string(write_error)}}
  }}
  const envelope = json_stringify({{
    profile: profile,
    control: control,
    outside: outside,
    outside_write: outside_write,
  }})
  harness.runtime.emit_response({{text: envelope}})
  return envelope
}}
"#,
        control_shim = control_shim.display(),
        outside_probe_file = outside_probe_file.display(),
        outside_shim = outside_shim.display(),
        outside_shell_marker = OUTSIDE_SHELL_MARKER,
        outside_write_target = outside_write_target.display(),
        project_root = project_root,
    )
}

/// Drive ONE arm through the real in-process engine.
///
/// Deliberately uses `BurinHostResponder`, not `LocalHostResponder`: the local
/// responder answers `host/call` with null for every method, and a null answer
/// short-circuits harn-vm's sandboxed spawn entirely (see the `#[ignore]` on
/// `macos_toolchain_sandbox.rs`).
///
/// The probe reaches the child through `command_run` (harn-hostlib's
/// `run_command` tool — the `run` tool the agent itself calls), NOT through
/// `harness.process.run`. That distinction is load-bearing: under ACP,
/// `process.exec` is a host-owned capability, and `BurinHostResponder` does not
/// claim `process` in its manifest, so `harness.process.run` fails with
/// `host operation 'process.exec' is not supported by BurinHostResponder`
/// before any sandbox decision is made. A probe written that way measures the
/// host manifest, not the seatbelt. `run_command` spawns in-process through
/// harn-vm's sandboxed spawn, which is where `active_sandbox_policy()` — and
/// therefore `HARN_HANDLER_SANDBOX` — actually decides.
async fn run_arm(
    requested: &'static str,
    selector: &str,
    profile: Option<&str>,
    guard: &EnvGuard,
    project_root: &str,
    pipeline_path: &str,
) -> ArmObservations {
    match selector {
        "absent" => guard.remove(HANDLER_SANDBOX_ENV),
        value => guard.set(HANDLER_SANDBOX_ENV, value),
    }
    // The persisted product opt-in, written where `BURIN_HOME` already points.
    // Absent for the selector arms, so they resolve the built-in default.
    let session_config = Path::new(project_root).join("config.json");
    match profile {
        Some(profile) => std::fs::write(
            &session_config,
            format!(r#"{{"tui":{{"session":{{"sandboxProfile":"{profile}"}}}}}}"#),
        )
        .expect("write session config"),
        None => {
            let _ = std::fs::remove_file(&session_config);
        }
    }

    // The production assembly: read the sandbox policy from the process the same
    // way `burin-tui-headless` and the macOS app do. `EngineConfig::default()`
    // would leave `sandbox` empty and never reach `load_sandbox_config_from_process`,
    // so the Worktree profile would never be requested and both arms would agree
    // vacuously.
    // The engine now asks Harn at startup whether this host can install the
    // confinement the resolved policy needs, so under `enforce` a host with no
    // backend refuses here instead of at the first spawn. That refusal is this
    // arm's mechanism-unavailable evidence, not a test failure: route it into
    // the same skip the per-command evidence feeds, or a Landlock-less runner
    // panics on the `expect` before ever reaching that check.
    let config = match EngineConfig::from_process_with_budget(project_root, BudgetConfig::default())
    {
        Ok(config) => config.without_provider_credentials(),
        Err(error) => {
            return ArmObservations {
                requested,
                control_error: error.to_string(),
                ..ArmObservations::unreached(requested)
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

    // A fresh ACP session defaults to `ask`, whose ActWithApproval tier clamps the
    // side-effect level to read_only and would refuse BOTH shims for a reason that
    // has nothing to do with the seatbelt. `code` is the ActAuto mode the eval and
    // headless lanes run in, and the mode under which `has_process_confinement()`
    // selects `SandboxProfile::Worktree`.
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
            session_prompt_params(&session_id, "run the handler-sandbox seatbelt probe"),
        )
        .expect("session/prompt request");
    let expires_at = Instant::now() + PROMPT_TIMEOUT;
    let mut text = String::new();
    loop {
        let raw = match timeout_at(expires_at, frames.recv()).await {
            Ok(Some(raw)) => raw,
            Ok(None) => panic!(
                "[{requested}] engine frame stream closed before prompt response id={prompt_id}"
            ),
            Err(_) => {
                panic!("[{requested}] timed out waiting for prompt response id={prompt_id}")
            }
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
                panic!("[{requested}] prompt error: {message}");
            }
            RenderEvent::EngineExited { reason } => {
                panic!("[{requested}] engine exited: {reason:?}")
            }
            _ => {}
        }
    }

    let envelope: Value = serde_json::from_str(&text)
        .unwrap_or_else(|error| panic!("[{requested}] probe emitted non-JSON: {error}\n{text}"));
    observations(requested, &envelope)
}

fn observations(requested: &'static str, envelope: &Value) -> ArmObservations {
    let leg = |name: &str, field: &str| -> String {
        envelope[name][field]
            .as_str()
            .unwrap_or_default()
            .to_string()
    };
    let control_stdout = leg("control", "stdout");
    let confined = if control_stdout.contains("CONFINED=yes") {
        Some(true)
    } else if control_stdout.contains("CONFINED=no") {
        Some(false)
    } else {
        None
    };
    let outside_stdout = leg("outside", "stdout");
    ArmObservations {
        requested,
        profile: envelope["profile"].as_str().unwrap_or_default().to_string(),
        control_ok: control_stdout.contains(CONTROL_MARKER)
            && envelope["control"]["exit_code"].as_i64() == Some(0),
        control_stdout,
        control_error: leg("control", "error"),
        control_stderr: leg("control", "stderr"),
        confined,
        outside_started: outside_stdout.contains(OUTSIDE_SHELL_MARKER),
        outside_payload_reached: outside_stdout.contains(OUTSIDE_MARKER),
        outside_stdout,
        outside_exit_code: envelope["outside"]["exit_code"].as_i64().unwrap_or(-1),
        outside_error: leg("outside", "error"),
        outside_write_refused: envelope["outside_write"]["refused"] == Value::Bool(true),
    }
}

/// True when an ON arm's failure is "this host has no sandbox mechanism" rather
/// than "the seatbelt let the exec through". Under `enforce`, an unavailable
/// backend is a loud refusal that names the mechanism (macOS without
/// `/usr/bin/sandbox-exec`; Linux without Landlock or seccomp), so it is
/// distinguishable from a real result instead of silently degrading the way
/// `warn` does.
///
/// The phrases are exact on purpose. A broad "any failure is a skip" predicate
/// would turn every future regression into a green run, which is the same class
/// of defect this file exists to close.
fn mechanism_unavailable(arm: &ArmObservations) -> bool {
    let evidence = format!("{} {}", arm.control_error, arm.control_stderr).to_ascii_lowercase();
    [
        "landlock is not available",
        "failed to create linux landlock ruleset",
        "failed to install the seccomp filter",
        "sandbox-exec",
        "to run unsandboxed",
        // The engine's startup preflight, which refuses before any child runs.
        "cannot provide the confinement",
    ]
    .iter()
    .any(|needle| evidence.contains(needle))
}

#[tokio::test(flavor = "multi_thread")]
async fn handler_sandbox_flag_decides_whether_out_of_root_script_is_read() {
    let _serialized = ENV_LOCK.lock().await;
    let guard = EnvGuard::new(&GUARDED_ENV);

    let project_temp = tempfile::TempDir::new().expect("temp project");
    // Canonicalize: macOS resolves /var -> /private/var, and the sandbox profile
    // compares the spellings literally.
    let project_dir = project_temp
        .path()
        .canonicalize()
        .expect("canonicalize project root");
    let project_root = project_dir.to_string_lossy().into_owned();

    // A SECOND temp dir, outside the project root. With the `system_runtime`
    // preset selected below (and `user_temp` therefore off) this is outside every
    // granted root on both backends: macOS grants /var/folders only via the
    // `user_temp` preset, and the Linux backend never grants /tmp at all.
    let outside_temp = tempfile::TempDir::new().expect("temp outside dir");
    let outside_dir = outside_temp
        .path()
        .canonicalize()
        .expect("canonicalize outside dir");

    let control_shim = project_dir.join("control-shim.sh");
    write_shim(&control_shim, CONTROL_SHIM);
    let outside_shim = outside_dir.join("outside-shim.sh");
    write_shim(&outside_shim, OUTSIDE_SHIM);
    let outside_probe_file = outside_dir.join("confinement-probe.txt");
    std::fs::write(&outside_probe_file, "outside\n").expect("write confinement probe file");
    let outside_write_target = outside_dir.join("harn-write-must-be-refused.txt");

    // The production sandbox input. `BURIN_SANDBOX_CONFIG` is not a test-only
    // override: the eval harness sets it on the production path
    // (`scripts/lib/run-eval/helper-sandbox.harn`) and `crates/burin-tui/ENV.md`
    // documents it. Naming `system_runtime` explicitly does two things: it makes
    // `has_process_confinement()` deterministically true (so the Worktree profile
    // is requested regardless of what dependency-root discovery finds on this
    // host), and it drops the default `user_temp` preset, which would otherwise
    // grant /var/folders and /tmp and make "outside the workspace" a lie.
    let sandbox_config = project_dir.join("sandbox.json");
    std::fs::write(
        &sandbox_config,
        r#"{"process":{"presets":["system_runtime"]}}"#,
    )
    .expect("write sandbox config");

    guard.set("HARN_PROJECT_ROOT", &project_root);
    guard.set("HARN_STATE_DIR", project_dir.join(".harn"));
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    // Point the session config at a directory with no `config.json`, so the
    // resolved profile is the built-in default rather than whatever the host
    // operator persisted in their own `~/.burin`.
    guard.set("BURIN_HOME", &project_dir);
    guard.set(BURIN_SANDBOX_CONFIG_ENV, &sandbox_config);

    let pipeline_temp = tempfile::TempDir::new().expect("temp pipeline dir");
    let pipeline_path = pipeline_temp.path().join("seatbelt-probe.harn");
    std::fs::write(
        &pipeline_path,
        probe_pipeline(
            &control_shim,
            &outside_probe_file,
            &outside_shim,
            &outside_write_target,
            &project_root,
        ),
    )
    .expect("write probe pipeline");
    let pipeline_path = pipeline_path.to_string_lossy().into_owned();

    // `enforce` runs FIRST as the mechanism probe: it is the one selector that
    // turns "this host cannot confine anything" into a loud, attributable refusal
    // instead of the silent `warn` degradation that would read as "the seatbelt
    // does not restrain the exec".
    let enforced = run_arm(
        "enforce",
        "enforce",
        None,
        &guard,
        &project_root,
        &pipeline_path,
    )
    .await;
    if mechanism_unavailable(&enforced) {
        eprintln!(
            "[6728] SKIPPED: this host has no working OS sandbox backend, so there is no \
             seatbelt for the flag to lift. control_error={:?} control_stderr={:?} \
             outside_error={:?}",
            enforced.control_error, enforced.control_stderr, enforced.outside_error
        );
        burin_tui_util::test_skip::emit_test_skip(
            "handler_sandbox_flag_decides_whether_out_of_root_script_is_read",
            "os-sandbox-backend-unavailable",
        );
        return;
    }

    let defaulted = run_arm(
        "absent",
        "absent",
        None,
        &guard,
        &project_root,
        &pipeline_path,
    )
    .await;
    let disabled = run_arm("off", "off", None, &guard, &project_root, &pipeline_path).await;
    // The product opt-in, with `off` still exported so the arm cannot be read
    // as the selector doing the work. This is the file's positive control: the
    // out-of-root script must be readable somewhere, or the three denials above
    // are consistent with a script that was never reachable.
    let opted_out = run_arm(
        "opt-in",
        "off",
        Some("unrestricted"),
        &guard,
        &project_root,
        &pipeline_path,
    )
    .await;
    let confined_arms = [&enforced, &defaulted, &disabled];
    let arms = [&enforced, &defaulted, &disabled, &opted_out];

    // Emit the full arm table BEFORE asserting. The first failing assertion
    // otherwise hides the other two arms, and this test's whole claim is a
    // comparison across arms.
    for arm in arms {
        eprintln!(
            "[6728] arm={} profile={:?} control_ok={} confined={:?} outside_started={} \
             outside_payload_reached={} outside_exit={} outside_write_refused={} \
             control_stdout={:?} outside_stdout={:?} outside_error={:?}",
            arm.requested,
            arm.profile,
            arm.control_ok,
            arm.confined,
            arm.outside_started,
            arm.outside_payload_reached,
            arm.outside_exit_code,
            arm.outside_write_refused,
            arm.control_stdout,
            arm.outside_stdout,
            arm.outside_error,
        );
    }

    // ---- Non-vacuity: every arm must have actually run a child process -------
    //
    // Without this an "everything was denied" host would satisfy both ON arms and
    // the denial would mean nothing.
    for arm in arms {
        assert!(
            arm.control_ok,
            "[{}] the IN-workspace control shim must run and print {CONTROL_MARKER}; an arm whose \
             reference leg produced nothing cannot support any reading of the discriminated leg. \
             stdout={:?} error={:?}",
            arm.requested, arm.control_stdout, arm.control_error,
        );
        assert!(
            !arm.control_stdout.is_empty(),
            "[{}] control stdout must be non-empty",
            arm.requested,
        );
        assert!(
            arm.outside_started,
            "[{}] the allowed system shell must start and print {OUTSIDE_SHELL_MARKER} before \
             reading the out-of-root script; stdout={:?} error={:?}",
            arm.requested, arm.outside_stdout, arm.outside_error,
        );
        assert!(
            arm.outside_error.is_empty(),
            "[{}] the discriminated leg must return a shell result, not a command_run error: {:?}",
            arm.requested,
            arm.outside_error,
        );
    }
    for arm in confined_arms {
        assert_eq!(
            arm.profile, "os_hardened",
            "[{}] every selector arm must resolve the SAME profile through \
             acp_sandbox_config -> policy_for_mode; if they disagree here, the selector is not \
             the only variable. `os_hardened` is also the reachability check on the confined default: \
             a default that resolved to `worktree` here would honor the selector again and the \
             `off` assertion below would be measuring nothing",
            arm.requested,
        );
    }
    assert_eq!(
        opted_out.profile, "unrestricted",
        "[opt-in] the persisted product opt-in must reach the resolved profile; got {:?}",
        opted_out.profile,
    );

    // ---- The flag RESOLVED, not merely exported ------------------------------
    //
    // Read out of the production child itself. harn-hostlib's `sandbox.enforced`
    // cannot answer this: it is `current_execution_policy().is_some()` and never
    // consults the flag, which is exactly why the two `.harn` probes in
    // `scripts/tests/` returned byte-identical results with and without it.
    assert_eq!(
        enforced.confined,
        Some(true),
        "[enforce] requested enforce, so the child MUST report itself confined; got stdout={:?}",
        enforced.control_stdout,
    );
    assert_eq!(
        defaulted.confined,
        Some(true),
        "[absent] the default fallback is `warn`, which still installs confinement; got stdout={:?}",
        defaulted.control_stdout,
    );
    assert_eq!(
        disabled.confined,
        Some(true),
        "[off] the confined default requires the OS mechanism, so an ambient \
         `HARN_HANDLER_SANDBOX=off` must NOT unconfine the child. This is the assertion the whole \
         change exists for; got stdout={:?}",
        disabled.control_stdout,
    );
    assert_eq!(
        opted_out.confined,
        Some(false),
        "[opt-in] leaving the sandbox through the product profile MUST actually unconfine the \
         child, or `unrestricted` is a label rather than an escape hatch; got stdout={:?}",
        opted_out.control_stdout,
    );

    // ---- The discrimination --------------------------------------------------
    assert!(
        opted_out.outside_payload_reached && opted_out.outside_exit_code == 0,
        "[opt-in] with the sandbox left through the product profile the shell MUST read the \
         out-of-root shim and print {OUTSIDE_MARKER}. This is the positive control for the three \
         denials below: it proves the script is genuinely reachable, so a denial is a policy \
         decision and not a missing or unreadable file. {}",
        opted_out.denial_evidence(),
    );
    assert!(
        !disabled.outside_payload_reached && disabled.outside_exit_code != 0,
        "[off] an ambient `off` must not buy the shell a read outside every granted root under \
         the confined default; it read instead. {}",
        disabled.denial_evidence(),
    );
    assert!(
        !enforced.outside_payload_reached && enforced.outside_exit_code != 0,
        "[enforce] the seatbelt MUST deny the shell reading a script outside every granted root; it ran \
         instead. {}",
        enforced.denial_evidence(),
    );
    assert!(
        !defaulted.outside_payload_reached && defaulted.outside_exit_code != 0,
        "[absent] the seatbelt MUST deny the shell reading a script outside every granted root with the flag \
         unset; it ran instead. {}",
        defaulted.denial_evidence(),
    );

    // ---- Relaxing the OS seatbelt must not unanchor Harn writes --------------
    //
    // Selector arms only. The opt-in arm asked for no path scoping at all, so a
    // refused write there would mean the escape hatch does not open.
    for arm in confined_arms {
        assert!(
            arm.outside_write_refused,
            "[{}] harn's file builtin must refuse an out-of-root write in EVERY selector arm; \
             HARN_HANDLER_SANDBOX governs the OS child-process seatbelt only",
            arm.requested,
        );
    }

    assert!(
        !opted_out.outside_write_refused,
        "[opt-in] the unrestricted profile drops path scoping too; a refused out-of-root write \
         means the opt-in did not reach Harn's file builtins",
    );

    eprintln!("[6728] 4 arms observed; all assertions held");
}

fn write_shim(path: &Path, body: &str) {
    std::fs::write(path, body).unwrap_or_else(|error| panic!("write {}: {error}", path.display()));
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
        .unwrap_or_else(|error| panic!("chmod {}: {error}", path.display()));
}
