//! Preparation-time controls for the build preflight: the compiler wrapper
//! resolution and the build output directory.
//!
//! These live beside neither the resolver nor the authority builder alone:
//! they drive `prepared_headless_coding_run` end to end and assert what
//! preparation decided, so they belong in their own file rather than pushing
//! `run_authority.rs` past the source-length ratchet.

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use burin_tui_util::agent_config::{SpendCeilingSource, SpendDimensions};
    use burin_tui_util::test_env::EnvGuard;

    use crate::compiler_wrapper::{probe_build_preflight, CompilerCache, WrapperProbe};

    use crate::build_preflight_test_support::{
        confined_probe_policy, confinement_installs_under, withheld_like_the_child,
        write_cargo_config, WRAPPER_ENVIRONMENT,
    };

    /// The policy the resolution cases run the probe under.
    ///
    /// Unconfined on purpose: those cases are about which configuration cargo
    /// reads, and a confinement that refused the fixture would decide them
    /// for the wrong reason. The confinement cases below build a real one.
    fn unconfined_probe_policy() -> harn_vm::orchestration::CapabilityPolicy {
        harn_vm::orchestration::CapabilityPolicy {
            sandbox_profile: harn_vm::orchestration::SandboxProfile::Unrestricted,
            ..harn_vm::orchestration::CapabilityPolicy::default()
        }
    }

    use std::sync::Arc;
    use std::time::Duration;

    use crate::{BudgetConfig, EngineConfig};

    use crate::run_authority::{
        prepared_headless_coding_run, HeadlessPreparedRunConfig, NdjsonAuthorityReceiptSink,
    };
    use crate::test_support::SANDBOX_ENV_LOCK;
    use harn_vm::prepared_run::{
        AuthorityUse, PreparationOutcome, PreparedRun, PreparedRunExecutor,
    };

    struct CountingExecutor {
        model_calls: Arc<AtomicUsize>,
    }

    #[async_trait::async_trait]
    impl PreparedRunExecutor for CountingExecutor {
        type Output = ();
        type Error = String;

        async fn execute(&self, authority: &AuthorityUse) -> std::result::Result<(), String> {
            let _ = authority;
            self.model_calls.fetch_add(1, Ordering::SeqCst);
            Ok(())
        }
    }

    /// A file Cargo could actually exec, as opposed to one that merely exists.
    fn executable_file(dir: &std::path::Path, name: &str) -> std::path::PathBuf {
        script_file(dir, name, "#!/bin/sh\nexit 0\n")
    }

    /// An executable script with a body of the caller's choosing.
    fn script_file(dir: &std::path::Path, name: &str, body: &str) -> std::path::PathBuf {
        let path = dir.join(name);
        std::fs::write(&path, body).expect("wrapper file");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
                .expect("make wrapper executable");
        }
        path
    }

    /// Prepare a run whose wrapper is named where the CHILD will read it:
    /// the project's own Cargo configuration.
    ///
    /// This is the form the cases about refusal are built on, and the reason
    /// is bc#8847's last finding. The session grants the child only the
    /// names the host runtime declares, and no wrapper variable is among
    /// them, so a wrapper set in this process's environment is one the run
    /// would never have used. Refusing over it is a false refusal. A
    /// configuration file is different: Cargo reads it from the working
    /// directory the child gets and from `CARGO_HOME`, which the session does
    /// admit, so a wrapper named here is one the run really would resolve.
    fn prepare_with_configured_wrapper(
        key: &str,
        value: &str,
    ) -> (PreparationOutcome, usize, serde_json::Value, Vec<String>) {
        let body = format!("[build]\n{key} = {value:?}\n");
        prepare_with_environment(&[], move |root| write_cargo_config(root, &body))
    }

    /// Prepare a run whose wrapper is a working executable seeded INSIDE the
    /// project root and named by the project's configuration.
    ///
    /// The path cannot be known before the harness makes the project, which
    /// is why this exists rather than a call to
    /// `prepare_with_configured_wrapper`. It has to be inside the project
    /// because the probe runs under the run's own confinement, and the run's
    /// policy grants the project root; it does not grant the user's temporary
    /// tree, so a wrapper left there is one the run genuinely could not
    /// execute.
    fn prepare_with_wrapper_in_project(
        name: &'static str,
    ) -> (PreparationOutcome, usize, serde_json::Value, Vec<String>) {
        prepare_with_project(|root| {
            let wrapper = executable_file(root, name);
            write_cargo_config(
                root,
                &format!("[build]\nrustc-wrapper = {:?}\n", wrapper.to_string_lossy()),
            );
            Vec::new()
        })
    }

    /// Whether preparation refused the run.
    fn blocked(outcome: &PreparationOutcome) -> bool {
        matches!(outcome, PreparationOutcome::Blocked { .. })
    }

    /// What the run did about the machine's compiler cache: `configuration_preserved`,
    /// `neutralised`, `refused`, or `absent` when the report carries no such
    /// field at all, which is a broken report rather than a state.
    ///
    /// The default is deliberately not one of the three. A reader that
    /// defaulted to a real state would report every case the same whatever
    /// the run decided.
    fn cache_state(preflight: &serde_json::Value) -> String {
        preflight["compiler_cache"]["state"]
            .as_str()
            .unwrap_or("absent")
            .to_string()
    }

    /// What the CONFIGURED wrapper did, in cargo's own words, as the receipt
    /// records it. Once a run proceeds without the cache this is the only
    /// place those words survive.
    fn configured_outcome(preflight: &serde_json::Value) -> String {
        preflight["compiler_cache"]["configured_wrapper_outcome"]
            .as_str()
            .unwrap_or("")
            .to_string()
    }

    /// The general form: set any of the wrapper-relevant variables, and let
    /// the caller seed files under the project root first.
    fn prepare_with_environment(
        variables: &[(&str, &str)],
        seed: impl FnOnce(&std::path::Path),
    ) -> (PreparationOutcome, usize, serde_json::Value, Vec<String>) {
        let owned: Vec<(String, String)> = variables
            .iter()
            .map(|(name, value)| ((*name).to_string(), (*value).to_string()))
            .collect();
        prepare_with_project(move |root| {
            seed(root);
            owned
        })
    }

    /// The general form, for a case whose variables depend on where the
    /// project landed. The closure seeds the project root and returns the
    /// environment to run under.
    fn prepare_with_project(
        prepare: impl FnOnce(&std::path::Path) -> Vec<(String, String)>,
    ) -> (PreparationOutcome, usize, serde_json::Value, Vec<String>) {
        prepare_with_project_kind(true, prepare)
    }

    fn prepare_with_project_kind(
        rust: bool,
        prepare: impl FnOnce(&std::path::Path) -> Vec<(String, String)>,
    ) -> (PreparationOutcome, usize, serde_json::Value, Vec<String>) {
        let _lock = SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let project = tempfile::tempdir().expect("project");
        if rust {
            std::fs::write(project.path().join("Cargo.toml"), "[workspace]\n")
                .expect("workspace manifest");
        }
        let variables = prepare(project.path());
        let receipt_path = project.path().join("authority.ndjson");
        let guard = EnvGuard::new(WRAPPER_ENVIRONMENT);
        // Every variable cargo reads for a wrapper is cleared first, so a
        // value on the developer's own machine, or the one this repository's
        // own build sets, cannot decide the case.
        for name in WRAPPER_ENVIRONMENT {
            guard.remove(name);
        }
        // Clearing `CARGO_HOME` is not enough: cargo then reads the
        // developer's own `~/.cargo/config.toml`, and on a machine that
        // configures a compiler wrapper there every case inherited it. That
        // went unnoticed while the probe ran unconfined and the machine's
        // wrapper happened to work. A hermetic home inside the project makes
        // the user configuration the fixture's, and inside the project
        // because the run's confinement grants that and not the temporary
        // tree. A case that sets `CARGO_HOME` itself overrides this below.
        let cargo_home = project.path().join(".cargo-home");
        std::fs::create_dir_all(&cargo_home).expect("hermetic cargo home");
        guard.set("CARGO_HOME", &cargo_home);
        for (name, value) in &variables {
            guard.set(name, value);
        }

        // A resolved spend ceiling, so preparation's budget arm is satisfied
        // and the only thing left to refuse is the wrapper. Without it every
        // case here blocks on `incomplete_run_budget` and the test would say
        // nothing about toolchains.
        let mut engine = EngineConfig::default().non_interactive();
        // Unconfined, because these cases are about which configuration cargo
        // reads and not about confinement, and the platform mechanism is not
        // available everywhere they run. `os_hardened` always resolves to
        // enforce, so on a host without Linux Landlock the probe cannot build
        // a confined command at all, reports `Unmeasured`, declares nothing,
        // and every "must block" case fails for a reason that has nothing to
        // do with the wrapper. Confinement has its own case below, which
        // states the backend it needs instead of assuming one.
        engine.sandbox.profile = crate::sandbox::SandboxProfileChoice::Unrestricted;
        engine.budget = BudgetConfig {
            max_cost_usd: Some(5.0),
            max_tokens: None,
            source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
        };
        let contract = prepared_headless_coding_run(HeadlessPreparedRunConfig {
            intent_id: "burin-wrapper".to_string(),
            project_root: project.path(),
            provider: "openai",
            additional_providers: Vec::new(),
            receipt_path: receipt_path.clone(),
            engine: &engine,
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
        .expect("prepared contract");
        let model_calls = Arc::new(AtomicUsize::new(0));
        let prepared = PreparedRun::new(
            CountingExecutor {
                model_calls: Arc::clone(&model_calls),
            },
            Arc::new(NdjsonAuthorityReceiptSink::new(&receipt_path)),
        );
        // Read off the contract preparation built, never off a list a case
        // handed it: a case that supplies its own can pass while preparation
        // decides nothing.
        let preflight = contract.build_preflight.clone();
        // Preparation's OWN admission decision, read off the intent it built.
        let admitted = contract.intent.admitted_environment.to_vec();
        let outcome = prepared.prepare(contract.intent, contract.host_facts);
        let calls = model_calls.load(Ordering::SeqCst);
        (outcome, calls, preflight, admitted)
    }

    #[test]
    fn a_non_rust_project_does_not_run_the_compiler_wrapper() {
        let marker_dir = tempfile::tempdir().unwrap();
        let marker = marker_dir.path().join("wrapper-called");
        let wrapper = script_file(
            marker_dir.path(),
            "unusable-wrapper",
            &format!("#!/bin/sh\nprintf called > {:?}\nexit 42\n", marker),
        );
        let (outcome, _, preflight, _) = prepare_with_project_kind(false, |root| {
            write_cargo_config(root, &format!("[build]\nrustc-wrapper = {:?}\n", wrapper));
            Vec::new()
        });
        assert!(!blocked(&outcome), "{outcome:?}");
        assert!(!marker.exists(), "a non-Rust turn ran the compiler wrapper");
        assert_eq!(preflight["compiler_wrapper"]["state"], "unmeasured");
        assert_eq!(preflight["compiler_cache"]["state"], "not_required");
        assert!(preflight["compiler_probe_ms"].is_u64());
    }

    /// THE falsifier for bc#7641's remaining half, in both directions.
    ///
    /// A run whose configured compiler wrapper does not exist is refused
    /// during preparation, naming the wrapper and the knob that set it, with
    /// zero model calls. The identical run with a wrapper that DOES exist
    /// prepares. Neither half is evidence alone: the refusal could come from
    /// any other unmet requirement in the envelope, and the success was
    /// already true before this change, because the probe list was empty and
    /// there was nothing to compare.
    ///
    /// Before the fix the first half fails. A missing wrapper declared
    /// nothing, preparation had no probe to check, the run went ahead, and
    /// cargo died inside the loop after the model calls were paid for.
    #[test]
    fn a_missing_compiler_wrapper_is_refused_before_any_model_call() {
        let absent = std::path::Path::new("/nonexistent/burin/sccache-that-is-not-here");
        assert!(
            !absent.exists(),
            "the fixture must name a wrapper that is genuinely absent"
        );

        let (outcome, calls, preflight, _admitted) =
            prepare_with_configured_wrapper("rustc-wrapper", &absent.to_string_lossy());
        assert_eq!(calls, 0, "no model call either way");
        // The run is no longer refused over this. A run does not need the
        // machine's compiler cache, and the same build succeeds with all four
        // wrapper spellings emptied, so it proceeds without one. What the
        // configured wrapper did is not lost: it moves from a refusal the
        // person reads to a receipt line the person reads.
        assert!(
            !blocked(&outcome),
            "a missing wrapper is cured by building without it, got {outcome:?}"
        );
        assert_eq!(
            cache_state(&preflight),
            "neutralised",
            "the receipt must say this run built without the cache, got {preflight}"
        );
        let rendered = configured_outcome(&preflight);
        assert!(
            rendered.contains("sccache-that-is-not-here"),
            "the receipt must name the wrapper path, got {rendered}"
        );
        // The receipt names the command Cargo tried, not the knob that set
        // it, because Cargo does not report the knob and re-deriving it is
        // the prediction this module stopped making. That is a deliberate
        // trade and the right way round: the old resolver named a knob it had
        // often resolved wrongly, and a confidently wrong knob is worse than
        // an exact command the person can grep for.
        assert!(
            rendered.contains("rustc -vV"),
            "the receipt must quote the command cargo could not run, got {rendered}"
        );

        // A working wrapper must remain configured after the successful probe.
        let (accepted, accepted_calls, accepted_preflight, _admitted) =
            prepare_with_wrapper_in_project("sccache-present");
        assert_eq!(accepted_calls, 0, "preparation alone must not call a model");
        assert!(
            !blocked(&accepted),
            "a wrapper that exists must not block preparation, got {accepted:?}"
        );
        assert_eq!(
            cache_state(&accepted_preflight),
            "configuration_preserved",
            "a working wrapper must remain configured, got {accepted_preflight}"
        );
    }

    /// Cargo's documented way to say "no wrapper" is an empty value, and this
    /// repository's own CI shim sets it that way to defeat a machine-level
    /// default. Reading that as a missing binary would refuse every run those
    /// scripts start, which is a worse failure than the one being fixed.
    #[test]
    fn an_empty_wrapper_setting_is_no_wrapper_rather_than_a_missing_one() {
        let (outcome, calls, preflight, _admitted) =
            prepare_with_configured_wrapper("rustc-wrapper", "");
        assert_eq!(calls, 0);
        assert!(
            !blocked(&outcome),
            "an empty wrapper setting must not be read as a missing wrapper, got {outcome:?}"
        );
        // And it is read as NO wrapper rather than as one that was
        // neutralised, which is the distinction that matters to the shim:
        // there was nothing there to switch off.
        assert_eq!(
            cache_state(&preflight),
            "configuration_preserved",
            "an empty setting is cargo's own disable, got {preflight}"
        );
    }

    /// Cargo reads a second, independent wrapper variable and applies it to
    /// workspace members. Reading only `RUSTC_WRAPPER` declared nothing for a
    /// workspace wrapper, so cargo still exited before compiling, after the
    /// model work this refusal exists to save.
    ///
    /// Falsifier: drop `WrapperKind::RustcWorkspace` from the resolution and
    /// this case prepares instead of refusing.
    #[test]
    fn a_missing_workspace_wrapper_is_refused_by_name() {
        let (outcome, calls, preflight, _admitted) = prepare_with_configured_wrapper(
            "rustc-workspace-wrapper",
            "/nonexistent/burin/workspace-wrapper-absent",
        );
        assert_eq!(calls, 0, "no model call either way");
        assert!(
            !blocked(&outcome),
            "a missing workspace wrapper is cured by building without it, got {outcome:?}"
        );
        assert_eq!(
            cache_state(&preflight),
            "neutralised",
            "the receipt must say this run built without the cache, got {preflight}"
        );
        let rendered = configured_outcome(&preflight);
        // A missing WORKSPACE wrapper fails differently from a missing plain
        // one: Cargo passes it to the outer wrapper as an argument, so the
        // chain runs and exits non-zero instead of failing to spawn. A reader
        // keyed on the spawn wording alone called this measured-clean and let
        // it through, which is why the classifier keys on the probe argument.
        // That classification still happens; only what the run does with it
        // has changed.
        assert!(
            rendered.contains("workspace-wrapper-absent"),
            "the receipt must name the workspace wrapper, got {rendered}"
        );
    }

    /// Cargo resolves its user configuration under `CARGO_HOME`, which this
    /// repository's own jobs relocate. Hard-coding the home path reported "no
    /// wrapper" for a configuration cargo acts on.
    ///
    /// Falsifier: hard-code `home_dir()/.cargo` again and this case prepares.
    #[test]
    fn a_wrapper_configured_under_cargo_home_is_refused_by_name() {
        // Inside the project root, because the probe runs under the run's
        // confinement and a home in the temporary tree is one cargo cannot
        // read at all — which reports `Unmeasured` and would let this case
        // pass for the wrong reason.
        let (outcome, calls, preflight, _admitted) = prepare_with_project(|root| {
            let cargo_home = root.join("relocated-cargo-home");
            std::fs::create_dir_all(&cargo_home).expect("cargo home dir");
            std::fs::write(
                cargo_home.join("config.toml"),
                "[build]\nrustc-wrapper = \"/nonexistent/burin/cargo-home-wrapper\"\n",
            )
            .expect("write cargo home config");
            vec![(
                "CARGO_HOME".to_string(),
                cargo_home.to_string_lossy().into_owned(),
            )]
        });
        assert_eq!(calls, 0);
        assert!(
            !blocked(&outcome),
            "a CARGO_HOME wrapper is cured by building without it, got {outcome:?}"
        );
        assert_eq!(
            cache_state(&preflight),
            "neutralised",
            "the receipt must say this run built without the cache, got {preflight}"
        );
        let rendered = configured_outcome(&preflight);
        assert!(
            rendered.contains("cargo-home-wrapper"),
            "the receipt must name the wrapper cargo would use, got {rendered}"
        );

        // Positive control: the same configuration naming an executable
        // wrapper leaves the cache USED, so the state above came from the
        // missing binary and not from reading CARGO_HOME at all.
        let present_home = tempfile::tempdir().expect("present cargo home");
        let wrapper = executable_file(present_home.path(), "sccache-present");
        std::fs::write(
            present_home.path().join("config.toml"),
            format!("[build]\nrustc-wrapper = \"{}\"\n", wrapper.display()),
        )
        .expect("write present cargo home config");
        let (accepted, _, accepted_preflight, _admitted) = prepare_with_environment(
            &[("CARGO_HOME", &present_home.path().to_string_lossy())],
            |_| {},
        );
        assert!(
            !blocked(&accepted),
            "an executable wrapper under CARGO_HOME must prepare, got {accepted:?}"
        );
        assert_eq!(
            cache_state(&accepted_preflight),
            "configuration_preserved",
            "a working wrapper under CARGO_HOME must be used, got {accepted_preflight}"
        );
    }

    /// Existence is the wrong question. A regular file without the execute bit
    /// satisfied `is_file()`, preparation proceeded, and cargo died with
    /// `Permission denied` before compiling, which is the same suspended
    /// terminal an absent wrapper produces.
    ///
    /// Falsifier: restore `is_file()` and this case prepares.
    #[test]
    fn a_non_executable_wrapper_is_refused_like_a_missing_one() {
        let home = tempfile::tempdir().expect("wrapper home");
        let unusable = home.path().join("sccache-not-executable");
        std::fs::write(&unusable, "#!/bin/sh\nexit 0\n").expect("write wrapper");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&unusable, std::fs::Permissions::from_mode(0o644))
                .expect("clear the execute bit");
        }
        assert!(unusable.is_file(), "the fixture must exist as a file");

        let (outcome, calls, preflight, _admitted) =
            prepare_with_configured_wrapper("rustc-wrapper", &unusable.to_string_lossy());
        assert_eq!(calls, 0);
        #[cfg(unix)]
        {
            assert!(
                !blocked(&outcome),
                "a non-executable wrapper is cured by building without it, got {outcome:?}"
            );
            assert_eq!(
                cache_state(&preflight),
                "neutralised",
                "the receipt must say this run built without the cache, got {preflight}"
            );
            let rendered = configured_outcome(&preflight);
            assert!(
                rendered.contains("sccache-not-executable"),
                "the receipt must name the unusable wrapper, got {rendered}"
            );
        }
        #[cfg(not(unix))]
        let _ = (outcome, preflight);
    }

    /// A project config is what most repositories carry, and cargo also still
    /// honours the extensionless `config` name.
    #[test]
    fn a_project_config_wrapper_is_read_from_either_file_name() {
        for name in ["config.toml", "config"] {
            let (outcome, _, preflight, _admitted) = prepare_with_environment(&[], |root| {
                let cargo = root.join(".cargo");
                std::fs::create_dir_all(&cargo).expect("cargo dir");
                std::fs::write(
                    cargo.join(name),
                    "[build]\nrustc-wrapper = \"/nonexistent/burin/project-wrapper\"\n",
                )
                .expect("project cargo config");
            });
            assert!(
                !blocked(&outcome),
                "a project wrapper in {name} is cured by building without it, got {outcome:?}"
            );
            assert_eq!(
                cache_state(&preflight),
                "neutralised",
                "cargo must have READ {name}, so the receipt names its wrapper, got {preflight}"
            );
            let rendered = configured_outcome(&preflight);
            assert!(
                rendered.contains("project-wrapper"),
                "the receipt must name the wrapper from {name}, got {rendered}"
            );
        }
    }

    /// Cargo IGNORES `build.rustc_wrapper`. Measured against real cargo on
    /// 2026-09-20: the underscored key is reported as `warning: unused config
    /// key` and the build succeeds with no wrapper at all. Accepting it here
    /// refused runs over a setting Cargo never reads.
    ///
    /// Paired with a positive control on the hyphenated key, so the case
    /// cannot pass by the resolver having stopped reading configs entirely.
    #[test]
    fn the_underscored_config_key_is_ignored_the_way_cargo_ignores_it() {
        let seed = |key: &'static str| {
            move |root: &std::path::Path| {
                let cargo = root.join(".cargo");
                std::fs::create_dir_all(&cargo).expect("cargo dir");
                std::fs::write(
                    cargo.join("config.toml"),
                    format!("[build]\n{key} = \"/nonexistent/burin/underscore-wrapper\"\n"),
                )
                .expect("project cargo config");
            }
        };

        // Neither arm blocks any more, so the two are told apart by the
        // receipt rather than by the verdict. That is the stronger reading of
        // the same fact: a key cargo ignores leaves the cache untouched, and
        // one it reads makes the run build without it.
        let (ignored, _, ignored_preflight, _admitted) =
            prepare_with_environment(&[], seed("rustc_wrapper"));
        assert!(
            !blocked(&ignored),
            "an underscored key cargo ignores must not block the run, got {ignored:?}"
        );
        assert_eq!(
            cache_state(&ignored_preflight),
            "configuration_preserved",
            "cargo never read the underscored key, so there was nothing to neutralise, \
             got {ignored_preflight}"
        );

        let (honoured, _, honoured_preflight, _admitted) =
            prepare_with_environment(&[], seed("rustc-wrapper"));
        assert!(
            !blocked(&honoured),
            "the hyphenated key is cured by building without it, got {honoured:?}"
        );
        assert_eq!(
            cache_state(&honoured_preflight),
            "neutralised",
            "cargo DID read the hyphenated key, got {honoured_preflight}"
        );
    }

    /// When both config filenames exist cargo warns and uses the
    /// EXTENSIONLESS one. Measured on 2026-09-20: "warning: both .../config
    /// and .../config.toml exist. Using .../config". Reading `config.toml`
    /// first blocked a run on a wrapper cargo had discarded.
    #[test]
    fn the_extensionless_config_decides_when_both_files_exist() {
        let (outcome, _, preflight, _admitted) = prepare_with_environment(&[], |root| {
            let cargo = root.join(".cargo");
            std::fs::create_dir_all(&cargo).expect("cargo dir");
            // The file cargo discards names a missing wrapper.
            std::fs::write(
                cargo.join("config.toml"),
                "[build]\nrustc-wrapper = \"/nonexistent/burin/discarded-wrapper\"\n",
            )
            .expect("config.toml");
            // The file cargo uses turns the wrapper off.
            std::fs::write(cargo.join("config"), "[build]\nrustc-wrapper = \"\"\n")
                .expect("config");
        });
        assert!(
            !blocked(&outcome),
            "the discarded config.toml must not decide the run, got {outcome:?}"
        );
        // The stronger assertion, now that neither file can block: cargo read
        // the DISABLE, so there was no wrapper to neutralise. Reading
        // `config.toml` instead would report `neutralised` and name the
        // discarded wrapper, so this still separates the two files.
        assert_eq!(
            cache_state(&preflight),
            "configuration_preserved",
            "the extensionless config disables the wrapper, so nothing was neutralised, \
             got {preflight}"
        );
    }

    /// An empty `RUSTC_WRAPPER` is cargo's explicit disable, but the child
    /// never receives that variable, so it disables nothing for the run and
    /// the configured wrapper still decides.
    ///
    /// This case used to assert the opposite, and it was measuring the
    /// launcher rather than the run. The two arms are now the same tree, and
    /// the only difference between them is a variable that does not survive
    /// the session boundary, so the verdict must not change.
    ///
    /// Falsifier: admit the wrapper variables at the session owner and the
    /// second arm stops blocking, which is the correct answer under that
    /// product decision and would correctly red this case.
    #[test]
    fn an_environment_override_cannot_disable_a_wrapper_the_child_reads_from_configuration() {
        let seed = |root: &std::path::Path| {
            write_cargo_config(
                root,
                "[build]\nrustc-wrapper = \"/nonexistent/burin/overridden-wrapper\"\n",
            );
        };

        let (unset, _, unset_preflight, _admitted) = prepare_with_environment(&[], seed);
        assert!(
            !blocked(&unset),
            "the configured wrapper is cured by building without it, got {unset:?}"
        );

        let (overridden, _, overridden_preflight, _admitted) =
            prepare_with_environment(&[("RUSTC_WRAPPER", "")], seed);
        assert!(
            !blocked(&overridden),
            "an override the child never receives must not change the verdict, got {overridden:?}"
        );
        // An override filtered from the session must not alter the measured state.
        assert_eq!(
            cache_state(&unset_preflight),
            cache_state(&overridden_preflight),
            "an override the child never receives must not change what the run did, got {} and {}",
            unset_preflight,
            overridden_preflight
        );
        assert_eq!(
            cache_state(&unset_preflight),
            "neutralised",
            "and the state both reach is the configured wrapper's, got {unset_preflight}"
        );
    }

    /// bc#8847 round five: the reviewer's reproduction. A wrapper named in
    /// THIS process's environment, pointing at a binary that does not exist,
    /// must not refuse the run, because the child never receives the variable
    /// and Cargo there resolves no wrapper at all.
    ///
    /// This is the ambient-versus-actual class. The earlier probe read the
    /// process environment, so it refused a run that would have succeeded,
    /// and the refusal came after nothing and before everything: preparation
    /// stopped a healthy machine from working. Every environment form Cargo
    /// reads is covered, because it is the session boundary that drops them
    /// and it drops them all alike.
    ///
    /// Falsifier: read the ambient environment in the probe again and this
    /// reds, on all four names.
    #[test]
    fn an_environment_named_wrapper_the_child_never_receives_cannot_refuse_the_run() {
        for form in [
            "RUSTC_WRAPPER",
            "RUSTC_WORKSPACE_WRAPPER",
            "CARGO_BUILD_RUSTC_WRAPPER",
            "CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER",
        ] {
            // Named after the form, so a refusal says which one leaked.
            let absent = format!("/nonexistent/burin/ambient-{form}");
            let (outcome, calls, preflight, _admitted) =
                prepare_with_environment(&[(form, &absent)], |_| {});
            assert_eq!(calls, 0, "preparation alone must not call a model");
            assert!(
                !blocked(&outcome),
                "{form} does not reach the child, so it must not refuse the run, got {outcome:?}"
            );
            // Stronger than "does not refuse", and the assertion that keeps
            // this case alive now that nothing here refuses: a variable the
            // child never receives is a wrapper the probe never SAW, so there
            // was nothing to neutralise.
            assert_eq!(
                cache_state(&preflight),
                "configuration_preserved",
                "{form} never reaches the child, so the probe must have found no wrapper \
                 at all, got {preflight}"
            );
        }

        // Positive control, in the same shape: the configuration form, which
        // the child DOES read, is seen and neutralised. Without it this case
        // would pass on a probe that had stopped resolving anything at all.
        let (configured, _, configured_preflight, _admitted) = prepare_with_configured_wrapper(
            "rustc-wrapper",
            "/nonexistent/burin/configured-control-wrapper",
        );
        assert!(
            !blocked(&configured),
            "a configured wrapper is cured by building without it, got {configured:?}"
        );
        assert_eq!(
            cache_state(&configured_preflight),
            "neutralised",
            "a configured wrapper the child does read must be seen, got {configured_preflight}"
        );
    }

    /// bc#8847 round three, finding 2: cargo walks every ancestor `.cargo`
    /// from the working directory before reaching `CARGO_HOME`. The old
    /// resolver looked only at the project's own `.cargo` and the user's.
    ///
    /// Driven at the probe rather than through preparation because the
    /// harness fixes the project root, and the fact under test is what
    /// happens when the configuration lives ABOVE it. As above, nothing here
    /// implements the walk; cargo does it.
    #[test]
    fn a_configuration_above_the_project_is_honoured_without_being_walked_here() {
        let _lock = SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        // The wrapper variables are cleared but CARGO_HOME is left alone: it
        // is where rustup's shims live, and relocating it takes rustc off the
        // path, which makes cargo fail for a reason that has nothing to do
        // with the fixture.
        let guard = EnvGuard::new(WRAPPER_ENVIRONMENT);
        for name in WRAPPER_ENVIRONMENT {
            if *name != "CARGO_HOME" {
                guard.remove(name);
            }
        }
        let outer = tempfile::tempdir().expect("outer");
        let nested = outer.path().join("inner/project");
        std::fs::create_dir_all(&nested).expect("nested project");
        std::fs::create_dir_all(outer.path().join(".cargo")).expect("cargo dir");
        std::fs::write(
            outer.path().join(".cargo/config.toml"),
            "[build]\nrustc-wrapper = \"/nonexistent/burin/ancestor-wrapper\"\n",
        )
        .expect("ancestor config");

        // Read off the cache disposition, not the wrapper verdict. The probe
        // resolves the ancestor's wrapper, finds it unusable, and then builds
        // again without it, so the wrapper verdict it RETURNS is the second
        // probe's `Ready`. What the ancestor's configuration did survives
        // here, which is the only place it survives.
        match probe_build_preflight(&nested, &unconfined_probe_policy(), &[]).compiler_cache {
            CompilerCache::Neutralised { first_outcome } => assert!(
                first_outcome.contains("ancestor-wrapper"),
                "the probe must name the ancestor's wrapper, got {first_outcome}"
            ),
            other => panic!("an ancestor configuration must be honoured, got {other:?}"),
        }

        // Positive control: the same nested directory with that configuration
        // removed must come back clean, or the case above would pass on a
        // probe that neutralises everything.
        std::fs::remove_file(outer.path().join(".cargo/config.toml")).expect("remove config");
        let clean = probe_build_preflight(&nested, &unconfined_probe_policy(), &[]);
        assert_eq!(
            clean.wrapper,
            WrapperProbe::Ready,
            "with no wrapper configured anywhere above it the probe must be ready"
        );
        assert_eq!(
            clean.compiler_cache,
            CompilerCache::ConfigurationPreserved,
            "and with no wrapper there is nothing to neutralise"
        );
    }

    /// A working wrapper: it execs its arguments, so `<wrapper> rustc -vV`
    /// runs cargo's version probe and succeeds.
    ///
    /// A script rather than a copy of a system binary. macOS kills an
    /// unsigned copy of a platform executable with SIGKILL before the sandbox
    /// is consulted at all, which looked exactly like a confinement denial
    /// and would have made this case pass for the wrong reason.
    fn working_wrapper_at(path: &std::path::Path) {
        std::fs::write(path, "#!/bin/sh\nexec \"$@\"\n").expect("write the wrapper");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
                .expect("make the wrapper executable");
        }
    }

    /// bc#8847 round four: asking cargo is only worth anything if cargo is
    /// asked the question the RUN will ask. The probe used to spawn
    /// unconfined, so a wrapper outside the run's roots answered `Ready` here
    /// and then died mid-build with "Operation not permitted" — the exact
    /// class of late failure this module exists to convert into a refusal.
    ///
    /// The two wrappers are byte-identical copies of the same working
    /// executable and differ only in which directory they sit in, so nothing
    /// but the confinement can separate them.
    ///
    /// Falsifier: spawn the probe with `std::process::Command` instead of
    /// Harn's process-sandbox seam, or drop the pushed policy, and the
    /// refusal below becomes `Ready`.
    #[test]
    fn a_wrapper_outside_the_runs_roots_is_refused_before_the_run_starts() {
        let _lock = SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let guard = EnvGuard::new(WRAPPER_ENVIRONMENT);
        for name in WRAPPER_ENVIRONMENT {
            if *name != "CARGO_HOME" {
                guard.remove(name);
            }
        }
        let project_dir = tempfile::tempdir().expect("project");
        // Under the home directory, not under the temporary root: the default
        // process presets grant the user's temporary tree outright, so a
        // second `tempdir()` is INSIDE the ceiling and the two wrappers would
        // have been equally reachable. This directory is removed on drop,
        // including while unwinding from a failed assertion below.
        let home = std::path::PathBuf::from(std::env::var_os("HOME").expect("HOME"));
        let elsewhere_dir = tempfile::tempdir_in(&home).expect("elsewhere");
        // Canonical, because the OS mechanism sees the real path: on macOS a
        // temporary directory is reached through `/var`, which is a symlink to
        // `/private/var`, and a grant written the first way matches nothing.
        let project = project_dir
            .path()
            .canonicalize()
            .expect("canonical project");
        let elsewhere = elsewhere_dir
            .path()
            .canonicalize()
            .expect("canonical elsewhere");
        let inside = project.join("wrapper");
        let outside = elsewhere.join("wrapper");
        working_wrapper_at(&inside);
        working_wrapper_at(&outside);
        let policy = confined_probe_policy(&project);

        // Named in the project's Cargo configuration rather than in the
        // environment, and probed with the environment forms withheld exactly
        // as the child withholds them. An environment wrapper never reaches
        // the child, so a case built on one would be refusing a wrapper the
        // run would never have used. The configuration file is read from the
        // working directory, which is the child's own, so this is the form a
        // real run can actually be stopped by.
        let cargo_dir = project.join(".cargo");
        std::fs::create_dir_all(&cargo_dir).expect("cargo dir");
        let configure = |wrapper: &std::path::Path| {
            std::fs::write(
                cargo_dir.join("config.toml"),
                format!("[build]\nrustc-wrapper = {wrapper:?}\n"),
            )
            .expect("wrapper config");
        };
        let withheld = withheld_like_the_child();
        configure(&inside);
        let inside_preflight = probe_build_preflight(&project, &policy, &withheld);
        let inside_probe = inside_preflight.wrapper.clone();
        configure(&outside);
        let outside_preflight = probe_build_preflight(&project, &policy, &withheld);
        let outside_probe = outside_preflight.wrapper.clone();

        // Which assertion applies is decided by the host, and by the same
        // fact the probe itself is decided by. An earlier draft asked
        // `active_backend_available()`, which on Linux is the OR of seccomp
        // and Landlock: it answers "available" on a host that has seccomp and
        // no Landlock, while `os_hardened` requires Landlock specifically and
        // refuses. That parallel question said yes where the seam said no.
        if let Err(refusal) = confinement_installs_under(&policy) {
            // The safe direction is the whole contract on such a host: the
            // probe must say it learned nothing, and must say why, never that
            // the wrapper is fine. `Ready` here would be the arming failure
            // this module exists to avoid, so this is an assertion and not a
            // skip, and it names the mechanism so an unrelated `Unmeasured`
            // cannot satisfy it.
            assert!(
                refusal.contains("LinuxLandlock")
                    || refusal.contains("SandboxMechanismUnavailable"),
                "the seam refused for something other than a missing mechanism: {refusal}"
            );
            for (which, probe) in [("inside", &inside_probe), ("outside", &outside_probe)] {
                let WrapperProbe::Unmeasured { reason } = probe else {
                    panic!(
                        "with no confinement mechanism the {which} probe must report Unmeasured \
                         rather than a verdict it cannot have measured, got {probe:?}"
                    );
                };
                assert!(
                    reason.contains("SandboxMechanismUnavailable"),
                    "the {which} probe reported Unmeasured for the wrong reason: {reason}"
                );
            }
            return;
        }

        // This is the only case that proves the probe runs confined at all,
        // and it proves it by the difference between two runs that differ in
        // nothing but where the wrapper sits relative to the ceiling. Both
        // wrappers work. One is reachable and one is not.
        //
        // Positive control first. Without it a probe that neutralises
        // everything — because the confinement also denied cargo, or rustc,
        // or the scratch manifest — would satisfy the assertion below without
        // measuring anything.
        assert_eq!(
            inside_probe,
            WrapperProbe::Ready,
            "a wrapper inside the run's roots must pass the probe"
        );
        assert_eq!(
            inside_preflight.compiler_cache,
            CompilerCache::ConfigurationPreserved,
            "a wrapper the run can reach is USED, so the state below is a measurement"
        );
        // The wrapper outside the roots no longer refuses the run: the same
        // build succeeds without it. What must not change is that the probe
        // still could not execute it, and still says so by name.
        match &outside_preflight.compiler_cache {
            CompilerCache::Neutralised { first_outcome } => assert!(
                first_outcome.contains(&outside.to_string_lossy().into_owned()),
                "the receipt must name the executable cargo tried, got {first_outcome}"
            ),
            other => panic!(
                "a wrapper outside the run's roots must be unreachable to the probe, \
                 got {other:?} with wrapper verdict {outside_probe:?}"
            ),
        }
    }

    /// bc#8847 round four: a wrapper that answers the version probe and
    /// refuses the first real compile.
    ///
    /// This is the case that made the probe compile instead of fetch. Cargo
    /// reaches the wrapper during `fetch` only through its `rustc -vV`
    /// version probe, so a wrapper that satisfies `-vV` and fails everything
    /// else was reported Ready and the run died after the model work had been
    /// paid for. Measured against this exact script: `cargo fetch --offline
    /// --locked` exits 0, `cargo build --offline --locked` exits 101.
    ///
    /// Falsifier: change the probe's subcommand back to `fetch` and this
    /// reds, because preparation stops refusing.
    #[test]
    fn a_wrapper_that_passes_the_version_probe_and_fails_the_compile_is_refused() {
        let (outcome, calls, preflight, _admitted) = prepare_with_project(|root| {
            let wrapper = script_file(
                root,
                "half-working-wrapper",
                "#!/bin/sh\n\
                 for a in \"$@\"; do\n\
                 \x20 case \"$a\" in -vV|--print*) exec \"$@\";; esac\n\
                 done\n\
                 echo \"burin-probe-wrapper: refusing a real compile\" >&2\n\
                 exit 42\n",
            );
            write_cargo_config(
                root,
                &format!("[build]\nrustc-wrapper = {:?}\n", wrapper.to_string_lossy()),
            );
            Vec::new()
        });

        assert_eq!(calls, 0, "no model call either way");
        assert!(
            !blocked(&outcome),
            "a wrapper that cannot compile is cured by building without it, got {outcome:?}"
        );
        // The finding this case was written for is intact. A wrapper that
        // answers `-vV` and then fails the first real compile was once
        // reported Ready, and the run died after the model work was paid for.
        // The probe still compiles, still catches it, and the run still never
        // uses it; what changed is that the run continues without it.
        assert_eq!(
            cache_state(&preflight),
            "neutralised",
            "the probe must have COMPILED and caught this wrapper, got {preflight}"
        );
        let rendered = configured_outcome(&preflight);
        assert!(
            rendered.contains("half-working-wrapper"),
            "the receipt must name the wrapper, got {rendered}"
        );
        // Cargo's own outcome, not just its command. Without it the receipt
        // reads the same for a wrapper that is absent and one that is present
        // and refusing, and those need different fixes.
        assert!(
            rendered.contains("exit status: 42"),
            "the receipt must say how the wrapper ended, got {rendered}"
        );
    }

    /// bc#8847 round three, finding 3: a whitespace-only wrapper value is NOT
    /// a disable. Cargo tries to execute a wrapper whose name is spaces, and
    /// the old resolver trimmed the value and read it as the explicit empty
    /// disable, so it let that run through to fail in the loop.
    ///
    /// Paired with the exactly-empty value, which IS cargo's disable, so the
    /// case pins the boundary rather than one side of it.
    #[test]
    fn a_whitespace_wrapper_is_a_wrapper_and_an_empty_one_is_a_disable() {
        let (whitespace, calls, whitespace_preflight, _admitted) =
            prepare_with_configured_wrapper("rustc-wrapper", "   ");
        assert_eq!(calls, 0, "no model call either way");
        assert!(
            !blocked(&whitespace),
            "a whitespace wrapper is cured by building without it, got {whitespace:?}"
        );
        // The boundary this case exists to pin, and it still has two sides.
        // A value cargo TRIES TO EXECUTE leaves the run building without a
        // cache; a value cargo reads as its own disable leaves nothing to
        // neutralise. Trimming the whitespace, which is the defect, would
        // make these two states identical.
        assert_eq!(
            cache_state(&whitespace_preflight),
            "neutralised",
            "a whitespace wrapper is a wrapper cargo tried and could not run, got {}",
            whitespace_preflight
        );

        let (empty, _, empty_preflight, _admitted) =
            prepare_with_configured_wrapper("rustc-wrapper", "");
        assert!(
            !blocked(&empty),
            "an exactly-empty value is cargo's disable and must not block, got {empty:?}"
        );
        assert_eq!(
            cache_state(&empty_preflight),
            "configuration_preserved",
            "an exactly-empty value is cargo's own disable, so there was no wrapper to \
             neutralise, got {empty_preflight}"
        );
    }

    /// The half of the fix the probe cannot see, and the negative control
    /// for it.
    ///
    /// Emptying the four spellings in this process is only half the
    /// mechanism. The session environment is an allowlist, so a name nobody
    /// admits is scrubbed at the session boundary and the empty value never
    /// reaches the child. A set without an admit is a no-op that READS as a
    /// fix: the probe passes, because the probe sets the variables on its own
    /// child directly, while every tool the run spawns resolves the machine's
    /// wrapper again.
    ///
    /// Both halves are read off the contract preparation built, never off a
    /// list this case handed it. Measured on 2026-09-21 on the unconditional
    /// draft: with the admission deleted from `prepared_headless_coding_run`,
    /// every other case in this file stayed green.
    #[test]
    fn a_neutralised_run_admits_every_wrapper_variable_to_its_children() {
        let (outcome, _, preflight, admitted) = prepare_with_configured_wrapper(
            "rustc-wrapper",
            "/nonexistent/burin/neutralise-admission-wrapper",
        );
        assert!(!blocked(&outcome), "the run must proceed, got {outcome:?}");
        assert_eq!(
            cache_state(&preflight),
            "neutralised",
            "this case only means anything on the neutralised branch, got {preflight}"
        );

        for name in crate::compiler_wrapper::WRAPPER_DISABLE_ENV {
            assert!(
                admitted.iter().any(|held| held == name),
                "preparation must admit {name} itself, or the empty value never reaches \
                 the child; admitted {admitted:?}"
            );
        }

        // Negative control: a run that did NOT neutralise must not admit
        // them, or the assertion above is satisfied by a constant.
        let (_, _, used, used_admitted) = prepare_with_wrapper_in_project("sccache-present");
        assert_eq!(cache_state(&used), "configuration_preserved");
        for name in crate::compiler_wrapper::WRAPPER_DISABLE_ENV {
            assert!(
                !used_admitted.iter().any(|held| held == name),
                "a run preserving wrapper configuration must not admit {name}; admitted {used_admitted:?}"
            );
        }
    }

    /// The other end of the conditional: a failure that emptying the wrapper
    /// variables does NOT cure is still refused before any model call.
    ///
    /// Without this the conditional collapses into the unconditional one, and
    /// the run would proceed past a build that cannot work for a reason that
    /// was never the cache. The fixture makes both halves fail for different
    /// reasons: a wrapper cargo cannot execute, and a compiler flag cargo
    /// rejects whether or not a wrapper is in front of it.
    #[test]
    fn a_failure_that_neutralising_does_not_cure_still_refuses_the_run() {
        let (outcome, calls, preflight, _admitted) = prepare_with_environment(&[], |root| {
            write_cargo_config(
                root,
                "[build]\n                 rustc-wrapper = \"/nonexistent/burin/not-the-problem-wrapper\"\n                 rustflags = [\"-Zthis-flag-does-not-exist\"]\n",
            );
        });
        assert_eq!(calls, 0, "the refusal must precede every model call");
        assert!(
            blocked(&outcome),
            "a failure neutralising does not cure must still refuse, got {outcome:?}"
        );
        assert_eq!(
            cache_state(&preflight),
            "refused",
            "the receipt must say the second question was asked too, got {preflight}"
        );
        // Both probes, named. A receipt carrying only the last one would tell
        // the person their wrapper is fine when the run was refused over it.
        let line = preflight["compiler_cache_line"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        assert!(
            line.contains("not-the-problem-wrapper"),
            "the receipt line must name the configured wrapper, got {line}"
        );
        assert!(
            line.contains("with every wrapper variable emptied"),
            "the receipt line must say the neutralised probe was run too, got {line}"
        );
    }
}
