//! Preparation-time controls for the build OUTPUT DIRECTORY.
//!
//! Split from `compiler_wrapper_authority_tests` when that file passed the
//! source-length cap. The two halves answer different questions of the same
//! preflight — which compiler the build runs and where it writes — and each
//! brings its own fixtures, so they divide cleanly.

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use burin_tui_util::agent_config::{SpendCeilingSource, SpendDimensions};
    use burin_tui_util::test_env::EnvGuard;

    use crate::compiler_wrapper::{probe_build_preflight, OutputDirectoryProbe, WrapperProbe};
    use crate::run_authority::{prepared_headless_coding_run, HeadlessPreparedRunConfig};
    use crate::test_support::SANDBOX_ENV_LOCK;
    use crate::{BudgetConfig, EngineConfig};

    use crate::build_preflight_test_support::{
        confined_probe_policy, confinement_installs_under, withheld_like_the_child,
        write_cargo_config, WRAPPER_ENVIRONMENT,
    };

    /// The one variable that can move a Rust build's output from the shell,
    /// restored so a case cannot leak into the next one.
    const OUTPUT_DIRECTORY_ENVIRONMENT: &[&str] = &["CARGO_TARGET_DIR"];

    /// Where Harn's process seam puts a confined child's build output, asked
    /// of that seam under the run's own policy rather than spelled here, so a
    /// Harn that moves it moves this too.
    fn relocated_output_directory(project: &std::path::Path) -> std::path::PathBuf {
        harn_vm::orchestration::push_execution_policy(confined_probe_policy(project));
        let env = harn_vm::process_sandbox::active_workspace_process_env();
        harn_vm::orchestration::pop_execution_policy();
        let (_, directory) = env
            .into_iter()
            .find(|(name, _)| name == "CARGO_TARGET_DIR")
            .expect("a path-scoped policy gives the child a workspace-local CARGO_TARGET_DIR");
        std::path::PathBuf::from(directory)
    }

    /// A project and a directory outside every granted root, both canonical.
    ///
    /// Canonical because the OS mechanism sees the real path: on macOS a
    /// temporary directory is reached through `/var`, which is a symlink to
    /// `/private/var`, and a grant written the first way matches nothing.
    /// Outside means under the home directory rather than under the
    /// temporary root, because the default process presets grant the user's
    /// temporary tree outright, so a second `tempdir()` is INSIDE the ceiling.
    fn project_and_outside_directory() -> (
        tempfile::TempDir,
        std::path::PathBuf,
        tempfile::TempDir,
        std::path::PathBuf,
    ) {
        let project_dir = tempfile::tempdir().expect("project");
        let home = std::path::PathBuf::from(std::env::var_os("HOME").expect("HOME"));
        let elsewhere_dir = tempfile::tempdir_in(&home).expect("elsewhere");
        let project = project_dir
            .path()
            .canonicalize()
            .expect("canonical project");
        let elsewhere = elsewhere_dir
            .path()
            .canonicalize()
            .expect("canonical elsewhere");
        (project_dir, project, elsewhere_dir, elsewhere)
    }

    /// A Cargo workspace with one member crate, the shape the review of
    /// bc#8910 measured: the workspace's output directory is `<root>/target`,
    /// and a probe that asked its own scratch package instead got
    /// `<root>/<scratch>/target`, a directory the run never builds in.
    ///
    /// No wrapper, stated in the project's own configuration with cargo's
    /// documented disable, so a machine whose user configuration names a
    /// wrapper that fails under confinement cannot decide the case before
    /// the output directory is reached.
    fn seed_rust_workspace(root: &std::path::Path) {
        let member = root.join("crates/app");
        std::fs::create_dir_all(member.join("src")).expect("member src");
        std::fs::write(
            root.join("Cargo.toml"),
            "[workspace]\nmembers = [\"crates/app\"]\n",
        )
        .expect("workspace manifest");
        std::fs::write(
            member.join("Cargo.toml"),
            "[package]\nname = \"actual-project\"\nversion = \"0.0.0\"\nedition = \"2021\"\n",
        )
        .expect("member manifest");
        std::fs::write(member.join("src/main.rs"), "fn main() {}\n").expect("member main");
        write_cargo_config(root, "[build]\nrustc-wrapper = \"\"\n");
    }

    /// Make the directory the run would build in unwritable, and say whether
    /// that took: a root user can write a read-only directory, and a case
    /// that asserted a refusal there would be asserting the wrong thing.
    fn make_output_directory_read_only(directory: &std::path::Path) -> bool {
        std::fs::create_dir_all(directory).expect("output directory");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(directory, std::fs::Permissions::from_mode(0o555))
                .expect("read-only output directory");
        }
        tempfile::tempdir_in(directory).is_err()
    }

    /// The probe measures the directory the RUN builds in, which under a
    /// path-scoped profile is the workspace-local one Harn hands the child,
    /// whatever the launching shell exported.
    ///
    /// This is the falsifier for the false refusal bc#8865 nearly shipped: the
    /// issue measured an inherited `CARGO_TARGET_DIR` outside the roots
    /// through the probe's own seam and reported a dying run, but the run's
    /// tools spawn through Harn's process seam, which relocates the output
    /// directory into the workspace. Measured through the shipped headless
    /// binary in `app/tests/build_output_directory.rs`. A probe that
    /// measured the inherited directory refused runs that work; this case
    /// reds if it ever does again.
    ///
    /// The second half is the genuine refusal: when the directory the run
    /// would build in cannot be written, the probe says so and names it.
    #[test]
    fn the_probe_measures_the_directory_the_run_builds_in() {
        let _lock = SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let guard = EnvGuard::new(WRAPPER_ENVIRONMENT);
        for name in WRAPPER_ENVIRONMENT {
            if *name != "CARGO_HOME" {
                guard.remove(name);
            }
        }
        let output_guard = EnvGuard::new(OUTPUT_DIRECTORY_ENVIRONMENT);
        let (_project_dir, project, _elsewhere_dir, elsewhere) = project_and_outside_directory();
        seed_rust_workspace(&project);
        let policy = confined_probe_policy(&project);
        let withheld = withheld_like_the_child();

        let inherited = elsewhere.join("target");
        output_guard.set("CARGO_TARGET_DIR", &inherited);
        let relocated_probe = probe_build_preflight(&project, &policy, &withheld).output_directory;

        // Which assertion applies is decided by the seam the probe itself
        // goes through, never by `active_backend_available()`: on Linux that
        // is the OR of seccomp and Landlock, so it says "available" on a host
        // that has seccomp and no Landlock while the product's profile
        // requires Landlock and refuses.
        if let Err(refusal) = confinement_installs_under(&policy) {
            assert!(
                refusal.contains("LinuxLandlock")
                    || refusal.contains("SandboxMechanismUnavailable"),
                "the seam refused for something other than a missing mechanism: {refusal}"
            );
            let OutputDirectoryProbe::Unmeasured { reason } = &relocated_probe else {
                panic!(
                    "with no confinement mechanism the probe must report Unmeasured rather \
                     than a verdict it cannot have measured, got {relocated_probe:?}"
                );
            };
            assert!(
                reason.contains("SandboxMechanismUnavailable"),
                "the probe reported Unmeasured for the wrong reason: {reason}"
            );
            return;
        }

        let relocated = relocated_output_directory(&project);
        assert_eq!(
            relocated_probe,
            OutputDirectoryProbe::Writable {
                directory: relocated.to_string_lossy().into_owned()
            },
            "an inherited output directory outside the roots is relocated into the workspace \
             by Harn's process seam, and the probe must measure that directory, not the \
             inherited one; inherited={}",
            inherited.display()
        );

        // The genuine refusal. Left in place for the second probe so the same
        // directory that was writable a moment ago is the one refused, and
        // nothing but its permissions changed.
        if !make_output_directory_read_only(&relocated) {
            eprintln!(
                "[8865] the read-only leg cannot be measured here: this user can write a \
                 read-only directory"
            );
            return;
        }
        let refused_probe = probe_build_preflight(&project, &policy, &withheld).output_directory;
        match refused_probe {
            OutputDirectoryProbe::Unwritable { directory, outcome } => {
                assert_eq!(
                    directory,
                    relocated.to_string_lossy(),
                    "the finding must name the directory the run builds in"
                );
                assert!(
                    !outcome.trim().is_empty(),
                    "the finding must say what the attempt ended with"
                );
            }
            other => panic!(
                "a build output directory the run cannot write must be refused by the probe, \
                 got {other:?}"
            ),
        }
    }

    /// The product path for the same two facts: an inherited output directory
    /// outside the roots PREPARES, and the report names the directory the run
    /// really builds in; a directory the run cannot write is refused before
    /// any model call, naming it.
    #[test]
    fn preparation_refuses_only_a_build_output_directory_the_run_cannot_write() {
        let _lock = SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let guard = EnvGuard::new(WRAPPER_ENVIRONMENT);
        for name in WRAPPER_ENVIRONMENT {
            if *name != "CARGO_HOME" {
                guard.remove(name);
            }
        }
        let output_guard = EnvGuard::new(OUTPUT_DIRECTORY_ENVIRONMENT);
        let (_project_dir, project, _elsewhere_dir, elsewhere) = project_and_outside_directory();
        seed_rust_workspace(&project);
        // The run's own confinement, not the unrestricted profile the
        // resolution cases use: this case is ABOUT the ceiling.
        let mut engine = EngineConfig::default().non_interactive();
        engine.sandbox.profile = crate::sandbox::SandboxProfileChoice::Worktree;
        engine.budget = BudgetConfig {
            max_cost_usd: Some(5.0),
            max_tokens: None,
            source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
        };
        if confinement_installs_under(&confined_probe_policy(&project)).is_err() {
            // Stated rather than skipped silently: on a host with no
            // confinement backend the probe declares nothing, and a refusal
            // invented from that would block runs for an unrelated reason.
            // The preflight report carries the reason instead, which the
            // report case below asserts.
            return;
        }

        // A launching shell with a shared build tree exported. The run's
        // child never sees it, so preparation must not refuse over it.
        output_guard.set("CARGO_TARGET_DIR", elsewhere.join("target"));
        let contract = prepare_headless(&project, &engine)
            .expect("an inherited output directory outside the roots must not refuse the run");
        let relocated = relocated_output_directory(&project);
        assert_eq!(
            contract.build_preflight["output_directory"],
            serde_json::json!({
                "state": "writable",
                "directory": relocated.to_string_lossy(),
            }),
            "the report must name the directory the run really builds in, got {}",
            contract.build_preflight
        );

        // The other direction, or the acceptance above is just a preflight
        // that never refuses.
        if !make_output_directory_read_only(&relocated) {
            eprintln!(
                "[8865] the read-only leg cannot be measured here: this user can write a \
                 read-only directory"
            );
            return;
        }
        let message = match prepare_headless(&project, &engine) {
            Err(refusal) => refusal.to_string(),
            Ok(contract) => panic!(
                "a run that cannot write its build output must be refused, got {}",
                contract.build_preflight
            ),
        };
        assert!(
            message.contains(&relocated.to_string_lossy().into_owned()),
            "the refusal must name the directory the build would write, got {message}"
        );
    }

    /// The other half of bc#8865: a probe that could not measure says so
    /// somewhere a person can read it.
    ///
    /// The reason used to be dropped at the call site, so a host where this
    /// preflight can never fire — a Linux runner with seccomp and no
    /// Landlock, measured on Blacksmith — looked exactly like a host where it
    /// fired and found nothing wrong. Whatever this host can measure, the
    /// report must name a state for both questions and must carry a reason
    /// whenever that state is `unmeasured`.
    /// The output directory is the PROJECT workspace's, asked of that
    /// workspace, not of the probe's own scratch package.
    ///
    /// Unrestricted, the one profile under which Harn does not relocate
    /// `CARGO_TARGET_DIR`, so the two answers differ: the workspace builds
    /// in `<root>/target`, the scratch in `<root>/<scratch>/target`.
    /// Falsifier: point the metadata query back at the scratch manifest and
    /// the directory reported here is one the run never writes.
    #[test]
    fn the_output_directory_is_the_project_workspaces_not_the_scratch_packages() {
        let _lock = SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let guard = EnvGuard::new(WRAPPER_ENVIRONMENT);
        for name in WRAPPER_ENVIRONMENT {
            if *name != "CARGO_HOME" {
                guard.remove(name);
            }
        }
        let output_guard = EnvGuard::new(OUTPUT_DIRECTORY_ENVIRONMENT);
        output_guard.remove("CARGO_TARGET_DIR");
        let project_dir = tempfile::tempdir().expect("project");
        let project = project_dir
            .path()
            .canonicalize()
            .expect("canonical project");
        seed_rust_workspace(&project);
        let policy = harn_vm::orchestration::CapabilityPolicy {
            workspace_roots: vec![project.to_string_lossy().into_owned()],
            sandbox_profile: harn_vm::orchestration::SandboxProfile::Unrestricted,
            ..harn_vm::orchestration::CapabilityPolicy::default()
        };
        let preflight = probe_build_preflight(&project, &policy, &withheld_like_the_child());
        assert_eq!(
            preflight.output_directory,
            OutputDirectoryProbe::Writable {
                directory: project.join("target").to_string_lossy().into_owned()
            },
            "the preflight must name the workspace's own output directory"
        );
        assert_eq!(preflight.wrapper, WrapperProbe::Ready);
    }

    /// A project with no Cargo workspace has no Rust build output directory,
    /// which is reported as nothing measured rather than as a directory of
    /// the probe's own invention; the wrapper is still measured.
    #[test]
    fn a_project_without_a_cargo_workspace_has_no_output_directory_to_measure() {
        let _lock = SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let guard = EnvGuard::new(WRAPPER_ENVIRONMENT);
        for name in WRAPPER_ENVIRONMENT {
            if *name != "CARGO_HOME" {
                guard.remove(name);
            }
        }
        let output_guard = EnvGuard::new(OUTPUT_DIRECTORY_ENVIRONMENT);
        output_guard.remove("CARGO_TARGET_DIR");
        let project_dir = tempfile::tempdir().expect("project");
        let project = project_dir
            .path()
            .canonicalize()
            .expect("canonical project");
        write_cargo_config(&project, "[build]\nrustc-wrapper = \"\"\n");
        let policy = harn_vm::orchestration::CapabilityPolicy {
            workspace_roots: vec![project.to_string_lossy().into_owned()],
            ..harn_vm::orchestration::CapabilityPolicy::default()
        };
        let preflight = probe_build_preflight(&project, &policy, &withheld_like_the_child());
        let OutputDirectoryProbe::Unmeasured { reason } = &preflight.output_directory else {
            panic!("no workspace means no directory to measure, got {preflight:?}");
        };
        assert!(
            reason.contains("no Cargo workspace"),
            "the reason must say the project has no workspace, got {reason}"
        );
        assert_eq!(preflight.wrapper, WrapperProbe::Ready);
    }

    #[test]
    fn the_preflight_report_says_what_it_could_not_measure() {
        let _lock = SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let guard = EnvGuard::new(WRAPPER_ENVIRONMENT);
        for name in WRAPPER_ENVIRONMENT {
            if *name != "CARGO_HOME" {
                guard.remove(name);
            }
        }
        let _output_guard = EnvGuard::new(OUTPUT_DIRECTORY_ENVIRONMENT);
        let project_dir = tempfile::tempdir().expect("project");
        let mut engine = EngineConfig::default().non_interactive();
        engine.sandbox.profile = crate::sandbox::SandboxProfileChoice::Unrestricted;
        engine.budget = BudgetConfig {
            max_cost_usd: Some(5.0),
            max_tokens: None,
            source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
        };
        let contract =
            prepare_headless(project_dir.path(), &engine).expect("an unconfined run prepares");
        let report = &contract.build_preflight;
        assert_eq!(report["schema"], "burin.build_preflight.v1");
        for question in ["compiler_wrapper", "output_directory"] {
            let state = report[question]["state"]
                .as_str()
                .unwrap_or_else(|| panic!("{question} must carry a state, got {report}"));
            if state == "unmeasured" {
                assert!(
                    report[question]["reason"].is_string(),
                    "an unmeasured {question} must say why, got {report}"
                );
            }
        }
    }

    /// With the linker made unusable, a run that declares it needs an
    /// executable is refused at preflight, and the refusal names the linker.
    ///
    /// This is the gap bc#9061 left open. The compile probe builds a library
    /// and never reaches a linker, so before this a run whose build must
    /// produce a binary passed preflight and then died at the link step, after
    /// the model calls that led to it were already paid for.
    ///
    /// The linker is broken through the project's own Cargo configuration,
    /// which the run's cargo reads because it builds inside the project.
    /// Nothing on the machine is touched. It is not broken through the
    /// launcher's `RUSTFLAGS`: the session environment withholds that name, so
    /// the run's cargo never sees it (see the case below).
    #[test]
    fn a_run_that_needs_an_executable_is_refused_when_it_cannot_link() {
        let _lock = SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let guard = EnvGuard::new(WRAPPER_ENVIRONMENT);
        for name in WRAPPER_ENVIRONMENT {
            if *name != "CARGO_HOME" {
                guard.remove(name);
            }
        }
        let _output_guard = EnvGuard::new(OUTPUT_DIRECTORY_ENVIRONMENT);
        let flags_guard = EnvGuard::new(&["RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS"]);
        flags_guard.remove("RUSTFLAGS");
        flags_guard.remove("CARGO_ENCODED_RUSTFLAGS");

        let project_dir = tempfile::tempdir().expect("project");
        write_cargo_config(
            project_dir.path(),
            "[target.'cfg(all())']\nlinker = \"/nonexistent/burin-link-probe-no-such-linker\"\n",
        );
        let mut engine = EngineConfig::default().non_interactive();
        engine.sandbox.profile = crate::sandbox::SandboxProfileChoice::Unrestricted;
        engine.budget = BudgetConfig {
            max_cost_usd: Some(5.0),
            max_tokens: None,
            source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
        };

        let text = match prepare_headless_needing_link(project_dir.path(), &engine) {
            Ok(contract) => panic!(
                "a run that cannot link an executable must be refused; it prepared with {}",
                contract.build_preflight
            ),
            Err(refusal) => format!("{refusal:#}"),
        };
        assert!(
            text.contains("burin-link-probe-no-such-linker"),
            "the refusal must name the linker the run could not reach: {text}"
        );
        assert!(
            text.contains("roots"),
            "the remedy is the run's roots: {text}"
        );
        // The false remedy bc#9061 removed. A linker's command line names the
        // build output directory, so this refusal must never send anyone to
        // move it.
        assert!(
            !text.contains("CARGO_TARGET_DIR") && !text.contains("build.target-dir"),
            "a link refusal must not send the reader to the output directory: {text}"
        );
    }

    /// A linker override only the launcher holds does not refuse the run.
    ///
    /// The session environment withholds `RUSTFLAGS`, so the run's cargo never
    /// sees it and would link. A probe that copied it from the launcher
    /// measured a build the run would not perform and refused a run that
    /// could have succeeded. Falsifier: copy the flags regardless of
    /// `withheld_environment` in `probe_link` and this is refused naming the
    /// missing linker.
    #[test]
    fn a_linker_override_the_run_does_not_see_does_not_refuse_it() {
        let _lock = SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let guard = EnvGuard::new(WRAPPER_ENVIRONMENT);
        for name in WRAPPER_ENVIRONMENT {
            if *name != "CARGO_HOME" {
                guard.remove(name);
            }
        }
        let _output_guard = EnvGuard::new(OUTPUT_DIRECTORY_ENVIRONMENT);
        let flags_guard = EnvGuard::new(&["RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS"]);
        flags_guard.remove("CARGO_ENCODED_RUSTFLAGS");
        flags_guard.set(
            "RUSTFLAGS",
            "-Clinker=/nonexistent/burin-link-probe-no-such-linker",
        );
        assert!(
            withheld_like_the_child()
                .iter()
                .any(|name| name == "RUSTFLAGS"),
            "this case is only meaningful while the session environment withholds RUSTFLAGS"
        );

        let project_dir = tempfile::tempdir().expect("project");
        let mut engine = EngineConfig::default().non_interactive();
        engine.sandbox.profile = crate::sandbox::SandboxProfileChoice::Unrestricted;
        engine.budget = BudgetConfig {
            max_cost_usd: Some(5.0),
            max_tokens: None,
            source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
        };

        let contract =
            prepare_headless_needing_link(project_dir.path(), &engine).unwrap_or_else(|refusal| {
                panic!("a launcher-only linker override must not refuse the run: {refusal:#}")
            });
        let report = &contract.build_preflight;
        assert_eq!(
            report["link"]["state"], "ready",
            "the run's cargo links without the withheld override, got {report}"
        );
    }

    /// A run that never said it needs an executable records `not_required`,
    /// and that is not the same claim as `ready`.
    ///
    /// The distinction is the whole point of the state. A reader who sees a
    /// green preflight has to be able to tell a run that linked from one that
    /// was never asked to link, because the second one has not been shown to
    /// be able to (#9079).
    #[test]
    fn a_run_that_needs_no_executable_records_that_nothing_was_linked() {
        let _lock = SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let guard = EnvGuard::new(WRAPPER_ENVIRONMENT);
        for name in WRAPPER_ENVIRONMENT {
            if *name != "CARGO_HOME" {
                guard.remove(name);
            }
        }
        let _output_guard = EnvGuard::new(OUTPUT_DIRECTORY_ENVIRONMENT);
        let project_dir = tempfile::tempdir().expect("project");
        let mut engine = EngineConfig::default().non_interactive();
        engine.sandbox.profile = crate::sandbox::SandboxProfileChoice::Unrestricted;
        engine.budget = BudgetConfig {
            max_cost_usd: Some(5.0),
            max_tokens: None,
            source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
        };
        let contract =
            prepare_headless(project_dir.path(), &engine).expect("an unconfined run prepares");
        let report = &contract.build_preflight;
        assert_eq!(
            report["link"]["state"], "not_required",
            "a run that declared no executable must say so, got {report}"
        );
        // The reason, because "nobody asked" has four causes and one of them
        // is a coverage gap. A state without its reason hides which.
        assert_eq!(
            report["link"]["reason"], "no_verifier",
            "not_required must carry why nobody asked, got {report}"
        );
        assert_ne!(
            report["link"]["state"], "ready",
            "`ready` claims a link that never happened, got {report}"
        );
        // Case 3 of the issue's falsifier, and the one that must not pass
        // vacuously: the output-directory reader is what bc#9061 stopped from
        // firing on a link failure, so a link verdict must never be reported
        // as an unwritable directory.
        assert_ne!(
            report["output_directory"]["state"], "unwritable",
            "the output-directory reader fired on a run with no link at all, \
             which is the false remedy bc#9061 removed, got {report}"
        );
    }

    /// The same preparation, for a run that declares it needs an executable.
    fn prepare_headless_needing_link(
        project: &std::path::Path,
        engine: &EngineConfig,
    ) -> anyhow::Result<crate::run_authority::PreparedHeadlessCodingRun> {
        prepared_headless_coding_run(HeadlessPreparedRunConfig {
            intent_id: "burin-link-probe".to_string(),
            project_root: project,
            provider: "openai",
            additional_providers: Vec::new(),
            receipt_path: project.join("authority.ndjson"),
            engine,
            time_budget: Duration::from_secs(60),
            spend_ceiling: engine.budget,
            time_ceiling: Duration::from_secs(600),
            provider_io: false,
            approval_available: false,
            cancellation: None,
            link_requirement: crate::link_probe::LinkRequirement::Required,
        })
    }

    /// `prepared_headless_coding_run` for a project and engine of the case's
    /// choosing, without the wrapper harness's fixed unconfined profile.
    fn prepare_headless(
        project: &std::path::Path,
        engine: &EngineConfig,
    ) -> anyhow::Result<crate::run_authority::PreparedHeadlessCodingRun> {
        prepared_headless_coding_run(HeadlessPreparedRunConfig {
            intent_id: "burin-output-directory".to_string(),
            project_root: project,
            provider: "openai",
            additional_providers: Vec::new(),
            receipt_path: project.join("authority.ndjson"),
            engine,
            time_budget: Duration::from_secs(30),
            spend_ceiling: engine.budget,
            time_ceiling: Duration::from_secs(30),
            provider_io: false,
            approval_available: true,
            cancellation: None,
            link_requirement: crate::link_probe::LinkRequirement::NotRequired {
                reason: crate::link_probe::LinkNotRequiredReason::NoVerifier,
            },
        })
    }
}
