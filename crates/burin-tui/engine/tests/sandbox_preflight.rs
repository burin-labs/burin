//! The confinement preflight must agree with what the host actually does.
//!
//! # What was unproven
//!
//! Harn decides whether it can confine a child inside each spawn. A run that
//! requires confinement on a host that cannot provide it therefore failed one
//! command at a time: an earlier default returned
//! `spawn_failed` with "Linux Landlock is not available" for every command the
//! agent ran, including its own verifier, and the agent kept going as though
//! its tools were merely broken.
//!
//! `crates/burin-tui/engine/src/sandbox.rs` now asks Harn once, before the run
//! starts, and turns a refusal into a startup error. This file holds that
//! answer to the host.
//!
//! # Why the obvious check is not used
//!
//! `harn_vm::process_sandbox::active_backend_available()` returns an
//! unconditional `true` on Linux: the backend counts as available because
//! seccomp is, while Landlock — the half that refuses the spawn — is probed
//! separately at preparation time. A gate built on that flag reads green on
//! exactly the host class it exists to catch, so the preflight asks the
//! production preparation path instead. These tests exist because that
//! substitution is only worth anything if the answer it gives matches reality.
//!
//! # The arms
//!
//! | arm | asserts |
//! |---|---|
//! | `unrestricted` | the probe can return `Prepared`, so a `Refused` elsewhere is a real signal and not a stuck value |
//! | confined + `off` | the fork-free preflight and a real confined spawn reach the SAME verdict on this host, with the selector set to the value that used to disable confinement |
//! | conversion | a refusal becomes a startup error naming the mechanism, the profile, who chose it, and the backend |
//! | engine startup | `EngineConfig` fails or succeeds to match the verdict the arm above observed |
//!
//! Two of those arms are host-selected, and both halves are exercised across
//! the fleet rather than assumed: the CI runner has no Landlock and takes the
//! refusal side, while a developer Mac and the Landlock-capable Linux host
//! take the enforcing side.

#![cfg(unix)]

use burin_tui_engine::{
    preflight_sandbox, unsatisfiable_confinement_error, BudgetConfig, EngineConfig, SandboxConfig,
    SandboxPreflight, SandboxProfileChoice, SandboxProfileSource, SandboxRefusalCause,
    BURIN_SANDBOX_CONFIG_ENV,
};

#[allow(dead_code)]
mod common;

use common::EnvGuard;

const HANDLER_SANDBOX_ENV: &str = "HARN_HANDLER_SANDBOX";

fn confined() -> SandboxConfig {
    SandboxConfig {
        profile: SandboxProfileChoice::Worktree,
        profile_source: SandboxProfileSource::Default,
        ..SandboxConfig::default()
    }
}

/// The ground truth the preflight is checked against: prepare a child the way
/// the agent's `run` tool does, and actually execute it.
///
/// This shares Harn's preparation path with the preflight on purpose. Harn is
/// the single owner of the confinement decision, so a second, independent
/// implementation in this test would be a competing answer rather than a
/// check. What the arm proves is the part that differs: whether a run that got
/// past preparation can really execute, and whether a refusal really stops it.
fn a_confined_child_actually_runs() -> Result<(), String> {
    let config = confined();
    let policy = harn_vm::orchestration::CapabilityPolicy {
        sandbox_profile: config.profile.effective_harn_profile(),
        // `.into()` for the same reason the production seams use it: Harn owns
        // how it stores this policy and has already changed it once.
        #[allow(clippy::useless_conversion)]
        process_sandbox: config.process.clone().into(),
        ..harn_vm::orchestration::CapabilityPolicy::default()
    };
    harn_vm::orchestration::push_execution_policy(policy);
    let outcome = (|| {
        let mut command = harn_vm::process_sandbox::std_command_for(
            "/bin/sh",
            &["-c".to_string(), "exit 0".to_string()],
        )
        .map_err(|error| error.to_string())?;
        let status = command
            .status()
            .map_err(|error| format!("spawn failed: {error}"))?;
        if status.success() {
            Ok(())
        } else {
            Err(format!("child exited {status}"))
        }
    })();
    harn_vm::orchestration::pop_execution_policy();
    outcome
}

/// Positive control. Without this, a preflight stuck on `Refused` would make
/// every host-selected assertion below agree with a broken probe.
#[test]
fn the_probe_returns_prepared_when_no_confinement_is_requested() {
    let guard = EnvGuard::new(&[HANDLER_SANDBOX_ENV, BURIN_SANDBOX_CONFIG_ENV]);
    guard.set(HANDLER_SANDBOX_ENV, "off");

    let opened = SandboxConfig {
        profile: SandboxProfileChoice::Unrestricted,
        profile_source: SandboxProfileSource::CommandLine,
        ..SandboxConfig::default()
    };
    assert_eq!(
        preflight_sandbox(&opened),
        SandboxPreflight::Prepared,
        "an unconfined run asks for no mechanism, so no host can refuse it"
    );
}

/// The load-bearing arm. A cheap fork-free answer is only worth having if it
/// is the same answer the expensive real one gives.
#[test]
fn the_preflight_verdict_matches_what_a_real_confined_child_does() {
    let guard = EnvGuard::new(&[HANDLER_SANDBOX_ENV, BURIN_SANDBOX_CONFIG_ENV]);
    // `off` on purpose, and it is the hostile value rather than a neutral one.
    // Burin's confined default resolves to a Harn profile that requires the
    // mechanism, so this selector no longer decides anything.
    // Setting it to the value that used to disable confinement is how this arm
    // says so: if the mapping ever slipped back to a profile that honors the
    // selector, both halves below would go quiet together and the file would
    // still pass.
    guard.set(HANDLER_SANDBOX_ENV, "off");

    let preflight = preflight_sandbox(&confined());
    let live = a_confined_child_actually_runs();
    eprintln!(
        "[preflight] backend={} preflight={preflight:?} live={live:?}",
        harn_vm::process_sandbox::active_backend_name()
    );

    match (&preflight, &live) {
        (SandboxPreflight::Unmeasured { reason }, _) => {
            panic!("sandbox availability was not measured: {reason}")
        }
        (SandboxPreflight::Prepared, Ok(())) => {}
        (SandboxPreflight::Refused { reason, .. }, Err(live_error)) => {
            assert!(
                !reason.trim().is_empty(),
                "a refusal with no reason cannot tell anyone which mechanism is missing"
            );
            assert!(
                live_error.contains(reason.as_str()) || reason.contains(live_error.as_str()),
                "the preflight and the real spawn refused for different reasons; the cheap answer \
                 is not standing in for the expensive one. preflight={reason:?} live={live_error:?}"
            );
        }
        (SandboxPreflight::Prepared, Err(live_error)) => panic!(
            "the preflight let a run start that this host cannot execute; this is the bc#7496 \
             failure the preflight exists to catch. live={live_error:?}"
        ),
        (SandboxPreflight::Refused { reason, .. }, Ok(())) => {
            panic!("the preflight refused a run this host can execute. reason={reason:?}")
        }
    }
}

/// Forced non-null read. Every other arm here is at the mercy of whatever
/// backend the host happens to have, so on a Landlock-capable machine they can
/// all agree on `Prepared` and prove nothing about the refusal path. This arm
/// makes the request unsatisfiable on every Linux host: a read denial inside a
/// writable root. Landlock is allow-only and bubblewrap renders the same
/// filesystem profile, so neither can hold that denial, and the confined
/// default (`os_hardened`) refuses any denial it cannot hold. A host with no
/// filesystem mechanism refuses earlier, for the mechanism's absence.
#[cfg(target_os = "linux")]
#[test]
fn the_probe_reports_a_refusal_when_the_policy_cannot_be_satisfied_at_all() {
    let guard = EnvGuard::new(&[HANDLER_SANDBOX_ENV, BURIN_SANDBOX_CONFIG_ENV]);
    guard.set(HANDLER_SANDBOX_ENV, "off");

    let writable = tempfile::tempdir().expect("writable root");
    let denied = writable.path().join("credentials");
    std::fs::create_dir(&denied).expect("denied subtree");
    let mut unsatisfiable = confined();
    unsatisfiable.process.write_roots = vec![writable.path().display().to_string()];
    unsatisfiable.process.read_deny_roots = vec![denied.display().to_string()];

    let SandboxPreflight::Refused { reason, cause } = preflight_sandbox(&unsatisfiable) else {
        panic!(
            "no Linux backend can hold a read denial inside a writable root, so the probe must be \
             able to report a refusal; a probe that cannot is not a probe"
        );
    };
    eprintln!("[preflight] forced refusal reason={reason:?}");
    if harn_vm::process_sandbox::active_backend_filesystem_available() {
        assert!(
            reason.contains("not enforced") && reason.contains("credentials"),
            "the refusal must carry Harn's own reason, naming the unheld denial, rather than a \
             Burin paraphrase: {reason:?}"
        );
    }
    assert!(
        unsatisfiable_confinement_error(&unsatisfiable, &reason, cause)
            .to_string()
            .contains(reason.as_str()),
        "the startup error must carry the reason through unchanged"
    );
}

/// A loopback grant must never be the reason a run refuses to start. Harn owns
/// the rule: with no launcher it drops that one grant and keeps the rest confined,
/// so the verdict with the grant equals the verdict without it.
#[cfg(target_os = "linux")]
#[test]
fn a_loopback_grant_without_a_launcher_does_not_change_the_preflight_verdict() {
    let guard = EnvGuard::new(&[HANDLER_SANDBOX_ENV, BURIN_SANDBOX_CONFIG_ENV]);
    guard.set(HANDLER_SANDBOX_ENV, "off");

    let mut granting = confined();
    granting.process.allow_tcp_loopback = true;
    granting.process.netns_launcher_path = None;

    assert_eq!(
        preflight_sandbox(&granting),
        preflight_sandbox(&confined()),
        "a loopback grant with no launcher must be withheld, not refused"
    );
}

/// The refusal has to reach a person as something they can act on. Harn names
/// the mechanism; this names which product choice demanded it.
#[test]
fn a_refusal_becomes_a_startup_error_naming_the_mechanism_and_the_chooser() {
    let harn_reason = "Linux Landlock is not available; OsHardened profile requires it";
    let error = unsatisfiable_confinement_error(
        &SandboxConfig {
            profile: SandboxProfileChoice::Worktree,
            profile_source: SandboxProfileSource::CommandLine,
            ..SandboxConfig::default()
        },
        harn_reason,
        SandboxRefusalCause::MechanismMissing,
    )
    .to_string();

    assert!(error.contains(harn_reason), "{error}");
    assert!(error.contains("worktree"), "{error}");
    assert!(error.contains("--sandbox-profile unrestricted"), "{error}");
    assert!(
        error.contains(HANDLER_SANDBOX_ENV),
        "the refusal must rule out the selector an operator reaches for first: {error}"
    );
    assert!(
        error.contains(harn_vm::process_sandbox::active_backend_name()),
        "the error must name the backend this build would have used: {error}"
    );

    // Negative control on the "who chose it" half: a different source must
    // produce different text, or the field is decoration.
    let defaulted = unsatisfiable_confinement_error(
        &confined(),
        harn_reason,
        SandboxRefusalCause::MechanismMissing,
    )
    .to_string();
    assert!(
        defaulted.contains("the sandbox is on by default"),
        "{defaulted}"
    );
    assert_ne!(error, defaulted);
}

/// The seam is only a gate if engine startup actually consults it.
#[test]
fn engine_startup_agrees_with_the_preflight_on_this_host() {
    let home = tempfile::tempdir().expect("config home");
    let guard = EnvGuard::new(&[
        HANDLER_SANDBOX_ENV,
        BURIN_SANDBOX_CONFIG_ENV,
        "BURIN_HOME",
        "BURIN_SKIP_KEYCHAIN",
    ]);
    guard.set(HANDLER_SANDBOX_ENV, "off");
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    // No `config.json` here, so the resolved profile is the confined default
    // rather than whatever this operator persisted.
    guard.set("BURIN_HOME", home.path());

    let preflight = preflight_sandbox(&confined());
    let started = EngineConfig::from_process_with_budget(
        EngineConfig::process_project_root(),
        BudgetConfig::default(),
    );
    eprintln!(
        "[preflight] startup preflight={preflight:?} started_ok={}",
        started.is_ok()
    );

    match preflight {
        SandboxPreflight::Unmeasured { reason } => {
            panic!("sandbox availability was not measured: {reason}")
        }
        SandboxPreflight::Prepared => {
            started.expect("a host that can confine must be able to start a confined run");
        }
        SandboxPreflight::Refused { reason, .. } => {
            let Err(error) = started else {
                panic!("a host that cannot confine must refuse the run at startup");
            };
            let error = error.to_string();
            assert!(
                error.contains(reason.trim_end()),
                "startup must carry Harn's reason so the missing mechanism is named once, at the \
                 top, instead of per command. reason={reason:?} error={error:?}"
            );
        }
    }
}

/// The test-harness opt-in must survive a config the test
/// wrote for its own reasons.
///
/// This is the branch a developer machine cannot reach.
/// `declare_sandbox_profile_for_host` returns before the merge on any host that
/// CAN confine, so the ordering bug it covers was green everywhere except the
/// Landlock-less CI runner, where a test that wrote `config.json` first lost the
/// opt-in and the binary refused to start. Driving the merge policy directly is
/// what makes the rule assertable here.
#[test]
fn the_test_opt_in_merges_into_a_config_the_test_already_wrote() {
    let existing = r#"{"tui":{"accessibilityMode":"auto"},"connectedServices":{"duffel":"on"}}"#;
    let merged = burin_tui_engine::test_session_config_with_opt_in(Some(existing))
        .expect("a config with no declared profile must gain the opt-in");
    let value: serde_json::Value = serde_json::from_str(&merged).expect("merged config is JSON");

    assert_eq!(
        value
            .pointer("/tui/session/sandboxProfile")
            .and_then(serde_json::Value::as_str),
        Some("unrestricted"),
        "the opt-in must be written: {merged}"
    );
    // The keys the test wrote must survive. A merge that clobbered them would
    // satisfy the assertion above while silently changing what the test is
    // about, which is the same class of defect as losing the opt-in.
    assert_eq!(
        value
            .pointer("/tui/accessibilityMode")
            .and_then(serde_json::Value::as_str),
        Some("auto"),
        "the caller's own keys must survive the merge: {merged}"
    );
    assert_eq!(
        value
            .pointer("/connectedServices/duffel")
            .and_then(serde_json::Value::as_str),
        Some("on"),
        "the caller's own keys must survive the merge: {merged}"
    );

    // Absent file: the same answer, built from nothing.
    let fresh = burin_tui_engine::test_session_config_with_opt_in(None)
        .expect("an absent config must still produce the opt-in");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&fresh)
            .expect("fresh config is JSON")
            .pointer("/tui/session/sandboxProfile")
            .and_then(serde_json::Value::as_str),
        Some("unrestricted"),
    );

    // NEGATIVE CONTROL: an explicit declaration wins. A test that pins a profile
    // is asking a question about confinement, and this must not answer it.
    // Without this the merge would happily overwrite a deliberate `worktree`.
    assert!(
        burin_tui_engine::test_session_config_with_opt_in(Some(
            r#"{"tui":{"session":{"sandboxProfile":"worktree"}}}"#
        ))
        .is_none(),
        "a declared profile must be left alone"
    );
}
