//! The static toolchain read-root registry, proved at the production seam.
//!
//! # What this proves, and what it does not
//!
//! Burin used to derive the sandbox's read roots by inspecting the project and
//! running toolchain queries (`engine/src/dependency_roots.rs`, deleted). The
//! registry replaces that with a fixed table. This test proves the registry is
//! the thing that decides: a tree named by a row is readable to a confined
//! child, and a tree not named by one is refused.
//!
//! It does NOT prove anything about the py-smoke `python3 -m pytest` failure.
//! That was `PYTHONUSERBASE` relocation
//! (`harn-vm/src/stdlib/sandbox/workspace_env.rs`), not a refused read, and it
//! is untouched by this change. The row exercised below is chosen because it is
//! a home-anchored row, not because it fixes that case.
//!
//! # What this test discriminates
//!
//! ONE arm, TWO reads, from inside the same production child process under the
//! same policy:
//!
//! | path                                | in the registry | expected |
//! |-------------------------------------|-----------------|----------|
//! | `$HOME/.local/lib/<probe>`          | yes             | READABLE |
//! | `$HOME/.not-a-registry-row/<probe>` | no              | DENIED   |
//!
//! Both live under the same fake `$HOME`, both are the same shape, and both are
//! read by the same shell in the same spawn. The only difference is
//! whether a registry row names the tree. That is what makes the READABLE
//! result attributable to the registry rather than to ambient openness: if the
//! sandbox were simply not confining this child, the second read would succeed
//! too, and this test would fail.
//!
//! # Traps this test is built to avoid
//!
//! * **A denial that is really an absence.** Both trees are created and both
//!   contain the same probe file, verified by reading them OUTSIDE the sandbox
//!   first. A failed read therefore means refused, not missing.
//! * **A vacuous arm.** The child prints a liveness marker before either read.
//!   An arm whose child never ran fails by name instead of reading as a clean
//!   pair of denials.
//! * **An ambient developer-tool dependency.** The child is absolute `/bin/sh`
//!   and uses shell builtins only. The test forces `PATH` to system directories,
//!   where macOS resolves `python3` through the Xcode shim, without granting the
//!   `developer_toolchains` preset merely to make the probe start.
//! * **Measuring the host manifest instead of the sandbox.** The child is
//!   spawned through `command_run` (harn-hostlib's `run_command` — the `run`
//!   tool the agent itself calls), which goes through harn-vm's sandboxed
//!   spawn. `harness.process.run` would fail on the host manifest before any
//!   sandbox decision was made.
//! * **A host with no sandbox mechanism.** The arm requests `enforce`, which
//!   turns "this host cannot confine anything" into a loud, attributable
//!   refusal rather than the silent `warn` degradation that would read as
//!   "everything is readable".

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

/// Printed by the child before either read. Its absence means the child never
/// ran, which is a different finding from a denial.
const LIVENESS_MARKER: &str = "REGISTRY-PROBE-ALIVE";

/// Reproduces the macOS builder layout where `python3` resolves through the
/// system developer-tool shim rather than a standalone Homebrew interpreter.
const SYSTEM_ONLY_PATH: &str = "/usr/bin:/bin";

/// The exact payload planted in both trees. Reading it is the operation the
/// sandbox decides on.
const PROBE_BODY: &str = "REGISTRY-READ-OK\n";

/// The child: one system shell, two reads, each independently caught so the
/// first outcome cannot hide the second. It uses no external commands, so its
/// liveness does not depend on PATH or a developer-tool installation.
const PROBE_SH: &str = r#"#!/bin/sh
printf '%s\n' 'REGISTRY-PROBE-ALIVE'

probe_read() {
  probe_value=''
  if IFS= read -r probe_value < "$2/burin-registry-probe.txt"; then
    printf 'PROBE-%s:OK:%s\n' "$1" "$probe_value"
  else
    printf 'PROBE-%s:DENIED\n' "$1"
  fi
}

probe_read registered "$1"
probe_read unregistered "$2"
if (printf 'write\n' > "$1/burin-registry-write.txt") 2>/dev/null; then
  printf '%s\n' 'PROBE-WRITE:ALLOWED'
else
  printf '%s\n' 'PROBE-WRITE:DENIED'
fi
"#;

fn probe_pipeline(
    script: &Path,
    registered: &Path,
    unregistered: &Path,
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
  const probe = try {{
    const result = command_run(
      harness.tools,
      ["/bin/sh", "{script}", "{registered}", "{unregistered}"],
      {{cwd: "{project_root}", timeout_ms: 60000}},
    )
    {{
      exit_code: to_int(result?.exit_code) ?? -1,
      stdout: to_string(result?.stdout ?? ""),
      stderr: to_string(result?.stderr ?? ""),
      error: "",
    }}
  }} catch (probe_error) {{
    {{exit_code: -1, stdout: "", stderr: "", error: to_string(probe_error)}}
  }}
  const envelope = json_stringify({{profile: profile, probe: probe}})
  harness.runtime.emit_response({{text: envelope}})
  return envelope
}}
"#,
        script = script.display(),
        registered = registered.display(),
        unregistered = unregistered.display(),
        project_root = project_root,
    )
}

#[tokio::test(flavor = "multi_thread")]
async fn a_registry_row_is_what_makes_a_home_anchored_tree_readable() {
    registry_probe(false).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_selected_toolchain_installation_is_readable_without_its_sibling() {
    registry_probe(true).await;
}

async fn registry_probe(selected_installation: bool) {
    let _serialized = ENV_LOCK.lock().await;

    let project_temp = tempfile::TempDir::new().expect("temp project");
    // macOS resolves /var -> /private/var and the seatbelt profile compares
    // spellings literally.
    let project_dir = project_temp
        .path()
        .canonicalize()
        .expect("canonicalize project root");
    let project_root = project_dir.to_string_lossy().into_owned();

    let home_temp = tempfile::TempDir::new().expect("temp home");
    let home_dir = home_temp.path().canonicalize().expect("canonicalize home");

    // `.local/lib` is the `python-user-site` registry row. `.not-a-registry-row`
    // is deliberately NOT in the table. Same parent, same contents, same shape.
    let registered = home_dir.join(if selected_installation {
        "runner/_work/_tool/Python/3.12/x64"
    } else {
        ".local/lib/python-probe"
    });
    let unregistered = home_dir.join(".not-a-registry-row/python-probe");
    for tree in [&registered, &unregistered] {
        std::fs::create_dir_all(tree).expect("probe tree");
        std::fs::write(tree.join("burin-registry-probe.txt"), PROBE_BODY).expect("probe file");
    }

    let script = project_dir.join("registry-probe.sh");
    std::fs::write(&script, PROBE_SH).expect("probe script");

    // Non-vacuity, established BEFORE the sandbox is involved: both trees are
    // genuinely readable by the exact child command. A later failure is
    // therefore a refusal, not a missing file or broken interpreter.
    let unconfined = std::process::Command::new("/bin/sh")
        .arg(&script)
        .arg(&registered)
        .arg(&unregistered)
        .env("PATH", SYSTEM_ONLY_PATH)
        .output()
        .expect("unconfined probe");
    let unconfined_stdout = String::from_utf8_lossy(&unconfined.stdout);
    assert!(
        unconfined.status.success()
            && unconfined_stdout.contains("PROBE-registered:OK:REGISTRY-READ-OK")
            && unconfined_stdout.contains("PROBE-unregistered:OK:REGISTRY-READ-OK")
            && unconfined_stdout.contains("PROBE-WRITE:ALLOWED"),
        "precondition: the exact child command must read both trees outside the sandbox; \
         stdout={unconfined_stdout:?} stderr={:?}",
        String::from_utf8_lossy(&unconfined.stderr),
    );

    let guard = EnvGuard::new(&[
        "HOME",
        "USERPROFILE",
        "HARN_PROJECT_ROOT",
        "HARN_STATE_DIR",
        "BURIN_SKIP_KEYCHAIN",
        "HARN_HANDLER_SANDBOX",
        BURIN_SANDBOX_CONFIG_ENV,
        "PATH",
        "pythonLocation",
    ]);

    // `system_runtime` alone: it makes `has_process_confinement()`
    // deterministically true, and it drops `developer_toolchains`, which would
    // otherwise grant home roots of its own and blur what the registry
    // contributed. It also drops `user_temp`, so the temp-dir homes above are
    // outside every preset root.
    let sandbox_config = project_dir.join("sandbox.json");
    std::fs::write(
        &sandbox_config,
        r#"{"process":{"presets":["system_runtime"]}}"#,
    )
    .expect("write sandbox config");

    guard.set("HOME", &home_dir);
    guard.set("USERPROFILE", &home_dir);
    guard.set("HARN_PROJECT_ROOT", &project_root);
    guard.set("HARN_STATE_DIR", project_dir.join(".harn"));
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    guard.set("HARN_HANDLER_SANDBOX", "enforce");
    guard.set(BURIN_SANDBOX_CONFIG_ENV, &sandbox_config);
    // On macOS this resolves `python3` to the system Xcode shim. The probe must
    // remain live without resolving or granting that developer-tool tree.
    guard.set("PATH", SYSTEM_ONLY_PATH);
    if selected_installation {
        guard.set("pythonLocation", &registered);
    } else {
        guard.remove("pythonLocation");
    }

    let pipeline_temp = tempfile::TempDir::new().expect("temp pipeline dir");
    let pipeline_path = pipeline_temp.path().join("registry-probe.harn");
    std::fs::write(
        &pipeline_path,
        probe_pipeline(&script, &registered, &unregistered, &project_root),
    )
    .expect("write probe pipeline");

    let envelope = run_probe(&project_root, &pipeline_path.to_string_lossy()).await;

    let profile = envelope["profile"].as_str().unwrap_or_default();
    let exit_code = envelope["probe"]["exit_code"].as_i64();
    let stdout = envelope["probe"]["stdout"].as_str().unwrap_or_default();
    let stderr = envelope["probe"]["stderr"].as_str().unwrap_or_default();
    let error = envelope["probe"]["error"].as_str().unwrap_or_default();

    // Emit everything before asserting: the first failing assertion otherwise
    // hides the observation that explains it.
    eprintln!(
        "[registry] profile={profile:?} exit_code={exit_code:?} stdout={stdout:?} \
         stderr={stderr:?} error={error:?}"
    );

    if mechanism_unavailable(stderr, error) {
        burin_tui_util::test_skip::emit_test_skip(
            "toolchain_read_root_registry",
            "os-sandbox-backend-unavailable",
        );
        eprintln!(
            "SKIPPED: this host has no working OS sandbox backend, so there is nothing to \
             confine and neither read would mean anything. stderr={stderr:?} error={error:?}"
        );
        return;
    }

    // Ask the product for the confined profile's effective name rather than
    // pinning the string. This assertion is a reachability check on the
    // sandbox, not a spelling test, and a literal here went stale the moment
    // the confined default was remapped from `worktree` to
    // `os_hardened`.
    assert_eq!(
        profile,
        burin_tui_engine::SandboxProfileChoice::default().effective_profile_name(),
        "the probe must run under the same confined profile the headless lane resolves"
    );
    assert_eq!(
        exit_code,
        Some(0),
        "the hermetic shell probe must finish successfully after measuring both reads; \
         stderr={stderr:?} error={error:?}"
    );
    assert!(
        stdout.contains(LIVENESS_MARKER),
        "the child must run and print {LIVENESS_MARKER}; a child that never ran cannot support \
         any reading of the two probe files. stderr={stderr:?} error={error:?}"
    );

    let registered_read = stdout
        .lines()
        .find(|line| line.starts_with("PROBE-registered:"));
    let unregistered_read = stdout
        .lines()
        .find(|line| line.starts_with("PROBE-unregistered:"));

    // The claim: the registry row is what makes the tree readable.
    assert_eq!(
        registered_read,
        Some("PROBE-registered:OK:REGISTRY-READ-OK"),
        "the selected registry row names this installation, so the confined child MUST \
         read the planted file. If this fails, the registry is not reaching sandbox policy"
    );

    // The control: without a row, the same shape under the same home is refused.
    // Without this, the assertion above would also pass on a host where the
    // sandbox simply was not confining reads at all.
    assert_eq!(
        unregistered_read,
        Some("PROBE-unregistered:DENIED"),
        "`$HOME/.not-a-registry-row` is in NO registry row, so the same confined child MUST be \
         refused. Both trees passed the exact unconfined probe above, so a success here means \
         the sandbox is not confining reads and the registered-tree result proves nothing"
    );
    assert!(
        stdout.lines().any(|line| line == "PROBE-WRITE:DENIED"),
        "registry roots grant reads but never writes: {stdout}"
    );

    eprintln!("[registry] registered tree READABLE, unregistered tree DENIED, as claimed");
}

/// Reads each named file; the last argument is the unregistered control.
const TOOLCHAIN_HOME_SH: &str = r#"#!/bin/sh
printf '%s\n' 'REGISTRY-PROBE-ALIVE'
for file in "$@"; do
  value=''
  if IFS= read -r value < "$file"; then
    printf 'READ %s:OK:%s\n' "$file" "$value"
  else
    printf 'READ %s:DENIED\n' "$file"
  fi
done
"#;

/// bc#12340: an eval Verify on a Linux host was denied
/// `~/.rustup/settings.toml` while the same cargo build passed outside the
/// sandbox. This runs the production child under the eval solve's policy
/// shape (no presets named, so the runtime defaults) with that host's layout,
/// where `~/.cargo` is a symlink to `~/.cargo-host`.
#[tokio::test(flavor = "multi_thread")]
async fn a_confined_child_reads_the_rust_toolchain_homes_under_the_default_presets() {
    let _serialized = ENV_LOCK.lock().await;
    let project_temp = tempfile::TempDir::new().expect("temp project");
    let project_dir = project_temp.path().canonicalize().expect("project root");
    let project_root = project_dir.to_string_lossy().into_owned();
    let home_temp = tempfile::TempDir::new().expect("temp home");
    let home = home_temp.path().canonicalize().expect("home");

    let settings = home.join(".rustup/settings.toml");
    let toolchain = home.join(".rustup/toolchains/stable-probe/lib/rustlib/probe.txt");
    let cargo_bin = home.join(".cargo/bin/probe.txt");
    let control = home.join(".not-a-registry-row/probe.txt");
    std::fs::create_dir_all(home.join(".cargo-host/bin")).expect("cargo host");
    std::os::unix::fs::symlink(home.join(".cargo-host"), home.join(".cargo")).expect("cargo link");
    for file in [&settings, &toolchain, &cargo_bin, &control] {
        std::fs::create_dir_all(file.parent().expect("parent")).expect("probe dir");
        std::fs::write(file, PROBE_BODY).expect("probe file");
    }
    let files = [&settings, &toolchain, &cargo_bin, &control];

    let script = project_dir.join("toolchain-home-probe.sh");
    std::fs::write(&script, TOOLCHAIN_HOME_SH).expect("probe script");
    let sandbox_config = project_dir.join("solve-process-sandbox.json");
    std::fs::write(
        &sandbox_config,
        r#"{"process":{"read_roots":[],"write_roots":[],"allow_tcp_loopback":false}}"#,
    )
    .expect("write sandbox config");

    let guard = EnvGuard::new(&[
        "HOME",
        "USERPROFILE",
        "HARN_PROJECT_ROOT",
        "HARN_STATE_DIR",
        "BURIN_SKIP_KEYCHAIN",
        "HARN_HANDLER_SANDBOX",
        BURIN_SANDBOX_CONFIG_ENV,
        "RUSTUP_HOME",
        "CARGO_HOME",
    ]);
    guard.set("HOME", &home);
    guard.set("USERPROFILE", &home);
    guard.set("HARN_PROJECT_ROOT", &project_root);
    guard.set("HARN_STATE_DIR", project_dir.join(".harn"));
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    guard.set("HARN_HANDLER_SANDBOX", "enforce");
    guard.set(BURIN_SANDBOX_CONFIG_ENV, &sandbox_config);
    guard.remove("RUSTUP_HOME");
    guard.remove("CARGO_HOME");

    let args = files
        .iter()
        .map(|file| format!("\"{}\"", file.display()))
        .collect::<Vec<_>>()
        .join(", ");
    let pipeline = probe_pipeline(&script, &settings, &control, &project_root).replace(
        &format!("\"{}\", \"{}\"", settings.display(), control.display()),
        &args,
    );
    let pipeline_temp = tempfile::TempDir::new().expect("temp pipeline dir");
    let pipeline_path = pipeline_temp.path().join("toolchain-home-probe.harn");
    std::fs::write(&pipeline_path, pipeline).expect("write probe pipeline");

    let envelope = run_probe(&project_root, &pipeline_path.to_string_lossy()).await;
    let stdout = envelope["probe"]["stdout"].as_str().unwrap_or_default();
    let stderr = envelope["probe"]["stderr"].as_str().unwrap_or_default();
    let error = envelope["probe"]["error"].as_str().unwrap_or_default();
    eprintln!("[toolchain-home] stdout={stdout:?} stderr={stderr:?} error={error:?}");
    if mechanism_unavailable(stderr, error) {
        burin_tui_util::test_skip::emit_test_skip(
            "a_confined_child_reads_the_rust_toolchain_homes_under_the_default_presets",
            "os-sandbox-backend-unavailable",
        );
        return;
    }
    assert!(
        stdout.contains(LIVENESS_MARKER),
        "the child never ran: {error}"
    );
    for file in [&settings, &toolchain, &cargo_bin] {
        let expected = format!("READ {}:OK:REGISTRY-READ-OK", file.display());
        assert!(
            stdout.lines().any(|line| line == expected),
            "{expected} in {stdout}"
        );
    }
    let denied = format!("READ {}:DENIED", control.display());
    assert!(
        stdout.lines().any(|line| line == denied),
        "an unregistered home tree must stay denied, or the reads above prove nothing: {stdout}"
    );
}

async fn run_probe(project_root: &str, pipeline_path: &str) -> Value {
    // Under `enforce`, the engine's startup preflight refuses on a host with
    // no OS sandbox backend, before any child exists. Hand that refusal back
    // as probe evidence so it reaches the mechanism-unavailable skip instead
    // of panicking here.
    let config = match EngineConfig::from_process_with_budget(project_root, BudgetConfig::default())
    {
        Ok(config) => config.without_provider_credentials(),
        Err(error) => {
            return serde_json::json!({
                "profile": "",
                "probe": {"stdout": "", "stderr": "", "error": error.to_string()},
            })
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

    // A fresh ACP session defaults to `ask`, which clamps to read_only and would
    // refuse the spawn for a reason unrelated to the registry. `code` is the
    // ActAuto mode the headless and eval lanes run in.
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
            session_prompt_params(&session_id, "run the toolchain read-root registry probe"),
        )
        .expect("session/prompt request");
    let expires_at = Instant::now() + PROMPT_TIMEOUT;
    let mut text = String::new();
    loop {
        let raw = match timeout_at(expires_at, frames.recv()).await {
            Ok(Some(raw)) => raw,
            Ok(None) => panic!("engine frame stream closed before prompt response id={prompt_id}"),
            Err(_) => panic!("timed out waiting for prompt response id={prompt_id}"),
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
                panic!("prompt error: {message}");
            }
            RenderEvent::EngineExited { reason } => panic!("engine exited: {reason:?}"),
            _ => {}
        }
    }
    serde_json::from_str(&text)
        .unwrap_or_else(|error| panic!("probe emitted non-JSON: {error}\n{text}"))
}

/// True when the failure is "this host has no sandbox mechanism" rather than a
/// policy decision. The phrases are exact: a broad "any failure is a skip"
/// predicate would turn every future regression green, which is the same class
/// of defect this file exists to close.
fn mechanism_unavailable(stderr: &str, error: &str) -> bool {
    let evidence = format!("{stderr} {error}").to_ascii_lowercase();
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
