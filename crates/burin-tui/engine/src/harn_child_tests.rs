use super::*;

fn local_only_boundary() -> String {
    burin_tui_util::privacy_profile::PrivacyProfile::default().host_boundary_json()
}

/// The interactive engine's inherited policy holds no privacy grant, so the
/// helper's ceiling must come from the capability, not the policy.
#[test]
fn model_helpers_always_carry_the_captured_ceiling() {
    let boundary = burin_tui_util::privacy_profile::HOST_BOUNDARY_ENV;
    let launcher = harn_vm::security::LauncherEnvironment::from_snapshot(BTreeMap::new());
    let policy = launcher
        .launch(harn_vm::security::EnvironmentPolicyKind::Inherited, vec![])
        .unwrap();
    assert!(
        harn_vm::security::lookup_env(&policy, boundary, &|_| None, &|_, _| None)
            .unwrap()
            .is_none(),
        "control: the inherited policy holds no ceiling"
    );
    let launch = crate::PreparedEngineLaunch {
        project_root: "/synthetic/project".into(),
        launcher,
        provider_credentials: None,
        github_login: None,
    };
    let capability = crate::ModelChildCapability::new(&launch, policy, local_only_boundary());
    let (environment, _) =
        launch::captured_model_environment(&Command::new("harn"), &capability).unwrap();
    assert_eq!(environment[boundary], local_only_boundary());

    let mut widened = Command::new("harn");
    widened.env(
        boundary,
        r#"{"reach":"any_hosted","allow_training_discounts":true}"#,
    );
    assert!(launch::captured_model_environment(&widened, &capability).is_err());
    let mut removed = Command::new("harn");
    removed.env_remove(boundary);
    assert!(launch::captured_model_environment(&removed, &capability).is_err());
}

#[test]
#[cfg(unix)]
fn model_helper_guardian_fixture() {
    if harn_hostlib::process::owner_death::guardian_requested() {
        harn_hostlib::process::owner_death::run_guardian_from_pipe().unwrap();
    }
}

#[test]
fn model_helper_closed_store_removes_native_case_equivalent_durable_inputs() {
    let chain = if cfg!(windows) {
        "harn_secret_providers"
    } else {
        "HARN_SECRET_PROVIDERS"
    };
    let file = if cfg!(windows) {
        "harn_secret_file_path"
    } else {
        "HARN_SECRET_FILE_PATH"
    };
    let launcher =
        harn_vm::security::LauncherEnvironment::from_snapshot(std::collections::BTreeMap::from([
            (chain.into(), "file,env".into()),
            (file.into(), "/synthetic/old-store".into()),
        ]));
    let policy = launcher
        .launch(harn_vm::security::EnvironmentPolicyKind::Inherited, vec![])
        .unwrap();
    let launch = crate::PreparedEngineLaunch {
        project_root: "/synthetic/project".into(),
        launcher,
        provider_credentials: None,
        github_login: None,
    };
    let capability = crate::ModelChildCapability::new(&launch, policy, local_only_boundary());
    let (environment, references) =
        launch::captured_model_environment(&Command::new("harn"), &capability).unwrap();
    assert!(references.is_empty());
    assert_eq!(environment["HARN_SECRET_PROVIDERS"], "env");
    assert_eq!(
        environment
            .keys()
            .filter(|name| name.eq_ignore_ascii_case("HARN_SECRET_PROVIDERS"))
            .count(),
        1
    );
    assert!(!environment
        .keys()
        .any(|name| name.eq_ignore_ascii_case("HARN_SECRET_FILE_PATH")));
}

#[test]
#[cfg(unix)]
fn model_helpers_execute_the_captured_binary_after_launcher_selection_changes() {
    for exit_code in [0, 23] {
        assert_captured_model_helper_execution(exit_code);
    }
}

#[cfg(unix)]
fn assert_captured_model_helper_execution(exit_code: i32) {
    use std::os::unix::fs::PermissionsExt;
    let _guardian = harn_hostlib::process::owner_death::install_guardian_reexec_args([
        "--exact",
        "harn_child::tests::model_helper_guardian_fixture",
        "--nocapture",
    ]);
    let guard = isolated_inputs();
    let root = tempfile::tempdir().unwrap();
    let first = root.path().join("captured-harn");
    let later = root.path().join("later-harn");
    // Plain output deliberately selects the process envelope even when the
    // guardian's test entry isolates all libtest output.
    for (path, output, status) in [
        (&first, "captured-a", exit_code),
        (&later, "{\"binary\":\"later-b\"}", 0),
    ] {
        std::fs::write(
            path,
            format!("#!/bin/sh\nprintf '%s\\n' '{output}'\nexit {status}\n"),
        )
        .unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    guard.set("BURIN_HARN_BINARY", &first);
    let launch = crate::PreparedEngineLaunch {
        project_root: root.path().into(),
        launcher: harn_vm::security::LauncherEnvironment::from_snapshot(
            std::collections::BTreeMap::from([
                (
                    "BURIN_HARN_BINARY".into(),
                    first.to_string_lossy().into_owned(),
                ),
                (
                    "HARN_STATE_DIR".into(),
                    root.path().join("state").to_string_lossy().into_owned(),
                ),
            ]),
        ),
        provider_credentials: None,
        github_login: None,
    };
    let policy = launch
        .launcher
        .launch(harn_vm::security::EnvironmentPolicyKind::Inherited, vec![])
        .unwrap();
    let capability = crate::ModelChildCapability::new(&launch, policy, local_only_boundary());
    guard.set("BURIN_HARN_BINARY", &later);
    guard.set("BURIN_HOME", root.path());
    let recaptured = burin_tui_util::harn_driver::run_pipeline(
        root.path().to_str().unwrap(),
        "title-gen",
        &[],
        false,
        &serde_json::Map::new(),
    )
    .unwrap();
    assert_eq!(
        recaptured["binary"], "later-b",
        "the former ambient helper path must reach the changed executable"
    );
    let value = burin_tui_util::harn_driver::run_model_pipeline(
        root.path().to_str().unwrap(),
        "title-gen",
        &[],
        false,
        &serde_json::Map::new(),
        &capability,
    )
    .unwrap();
    assert_eq!(value["exit_code"], exit_code);
    assert_eq!(
        value["stdout"].as_str().unwrap().lines().last(),
        Some("captured-a")
    );
    let settled = capability.revoke_and_settle(Duration::ZERO);
    if exit_code == 0 {
        settled.unwrap();
    } else {
        assert_eq!(settled.unwrap_err().kind(), io::ErrorKind::Other);
    }
    assert!(burin_tui_util::harn_driver::run_model_pipeline(
        root.path().to_str().unwrap(),
        "title-gen",
        &[],
        false,
        &serde_json::Map::new(),
        &capability,
    )
    .is_err());
}

#[test]
fn revocation_closes_new_admissions_but_a_reserved_spawn_still_requires_settlement() {
    use harn_hostlib::process::{
        install_spawner, MockProcessConfig, MockSpawner, ProcessError, ProcessSpawner,
    };
    use std::sync::Arc;

    struct RevokeAtSpawn {
        capability: crate::ModelChildCapability,
        delegate: Arc<MockSpawner>,
    }
    impl ProcessSpawner for RevokeAtSpawn {
        fn spawn(&self, spec: SpawnSpec) -> Result<Box<dyn ProcessHandle>, ProcessError> {
            // Exact deterministic interleaving: admission/check completed,
            // but the physical spawn boundary has not returned its handle.
            self.capability.revoke();
            self.delegate.spawn(spec)
        }
    }
    let root = tempfile::tempdir().unwrap();
    let executable = root.path().join("synthetic-harn");
    std::fs::write(&executable, "mocked executable; never launched").unwrap();
    let launcher =
        harn_vm::security::LauncherEnvironment::from_snapshot(std::collections::BTreeMap::from([
            (
                "BURIN_HARN_BINARY".into(),
                executable.to_string_lossy().into_owned(),
            ),
            (
                "HARN_STATE_DIR".into(),
                root.path().join("state").to_string_lossy().into_owned(),
            ),
        ]));
    let policy = launcher
        .launch(harn_vm::security::EnvironmentPolicyKind::Inherited, vec![])
        .unwrap();
    let launch = crate::PreparedEngineLaunch {
        project_root: root.path().into(),
        launcher,
        provider_credentials: None,
        github_login: None,
    };
    let capability = crate::ModelChildCapability::new(&launch, policy, local_only_boundary());
    let delegate = Arc::new(MockSpawner::new());
    delegate.enqueue(MockProcessConfig {
        exit_status: None,
        ..Default::default()
    });
    let spawner = Arc::new(RevokeAtSpawn {
        capability: capability.clone(),
        delegate: delegate.clone(),
    });
    let _owner = install_spawner(spawner);
    let result = burin_tui_util::harn_driver::run_model_pipeline(
        root.path().to_str().unwrap(),
        "title-gen",
        &["--json".into()],
        true,
        &serde_json::Map::new(),
        &capability,
    );
    assert!(result.is_err());
    assert_eq!(
        delegate.captured().len(),
        1,
        "the reserved physical spawn was reached"
    );
    assert!(
        capability.revoke_and_settle(Duration::ZERO).is_err(),
        "incomplete cleanup must remain unknown"
    );
    let later = burin_tui_util::harn_driver::run_model_pipeline(
        root.path().to_str().unwrap(),
        "title-gen",
        &["--json".into()],
        true,
        &serde_json::Map::new(),
        &capability,
    );
    assert!(later.is_err());
    assert_eq!(
        delegate.captured().len(),
        1,
        "revoked admission must not reach a second spawn"
    );
}

#[test]
fn captured_model_children_keep_the_engine_store_after_project_inputs_change() {
    use harn_vm::secrets::SecretProvider;
    let guard = isolated_inputs();
    let home = tempfile::tempdir().unwrap();
    guard.set("BURIN_HOME", home.path());
    guard.set("BURIN_TUI_CONFIG_DIR", home.path());
    let root = tempfile::tempdir().unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(&root.path().to_string_lossy());
    std::fs::write(
        root.path().join(".env"),
        "OPENAI_API_KEY=synthetic-engine-a\n",
    )
    .unwrap();
    let launch =
        crate::PreparedEngineLaunch::capture(&crate::EngineConfig::default(), root.path()).unwrap();
    let policy = launch
        .launcher
        .launch(harn_vm::security::EnvironmentPolicyKind::Inherited, vec![])
        .unwrap();
    let capability = crate::ModelChildCapability::new(&launch, policy, local_only_boundary());
    std::fs::write(
        root.path().join(".env"),
        "OPENAI_API_KEY=synthetic-new-project-b\n",
    )
    .unwrap();
    let mut command = Command::new("harn");
    command
        .current_dir(root.path())
        .args(["run", "title-gen.harn"]);
    // This is the former helper path: it recaptures the modified project.
    let recaptured = contained_spec(&command, LaunchCredentials::Resolved).unwrap();
    burin_tui_util::test_env::assert_key(
        recaptured.env.get("OPENAI_API_KEY").map(String::as_str),
        Some("synthetic-new-project-b"),
        "the environment of a model child",
    );
    let (captured, references) = launch::captured_model_environment(&command, &capability).unwrap();
    let reference = captured
        .get("OPENAI_API_KEY")
        .expect("engine reference must remain selected");
    assert!(harn_vm::secrets::parse_secret_ref(reference)
        .unwrap()
        .is_some());
    assert_eq!(references.len(), 1);
    assert!(!captured
        .values()
        .any(|value| value == "synthetic-engine-a" || value == "synthetic-new-project-b"));
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let provider = capability.provider().expect("captured engine provider");
    let handoff = runtime
        .block_on(harn_vm::secrets::ParentSecretHandoff::capture(
            &*provider, references,
        ))
        .unwrap();
    let mut pipe = Vec::new();
    handoff.write_to(&mut pipe).unwrap();
    let received = harn_vm::secrets::ParentSecretHandoff::read_from(pipe.as_slice()).unwrap();
    let closed_provider = received.into_provider();
    let id = harn_vm::secrets::parse_secret_ref(reference)
        .unwrap()
        .unwrap();
    let value = runtime.block_on(closed_provider.get(&id)).unwrap();
    assert!(value.with_exposed(|bytes| bytes == b"synthetic-engine-a"));
    let next_launch =
        crate::PreparedEngineLaunch::capture(&crate::EngineConfig::default(), root.path()).unwrap();
    let next_policy = next_launch
        .launcher
        .launch(harn_vm::security::EnvironmentPolicyKind::Inherited, vec![])
        .unwrap();
    let next_capability =
        crate::ModelChildCapability::new(&next_launch, next_policy, local_only_boundary());
    let (_, next_references) =
        launch::captured_model_environment(&command, &next_capability).unwrap();
    let next_provider = next_capability.provider().unwrap();
    let next_handoff = runtime
        .block_on(harn_vm::secrets::ParentSecretHandoff::capture(
            &*next_provider,
            next_references,
        ))
        .unwrap();
    let mut next_pipe = Vec::new();
    next_handoff.write_to(&mut next_pipe).unwrap();
    let next_received = harn_vm::secrets::ParentSecretHandoff::read_from(next_pipe.as_slice())
        .unwrap()
        .into_provider();
    let next_value = runtime.block_on(next_received.get(&id)).unwrap();
    assert!(next_value.with_exposed(|bytes| bytes == b"synthetic-new-project-b"));
    let original_again = runtime.block_on(closed_provider.get(&id)).unwrap();
    assert!(original_again.with_exposed(|bytes| bytes == b"synthetic-engine-a"));
    command.env("OPENAI_API_KEY", "synthetic-command-injection");
    assert!(launch::captured_model_environment(&command, &capability).is_err());
}

fn isolated_inputs() -> burin_tui_util::test_env::EnvGuard {
    let mut keys = harn_vm::security::environment_policy::provider_credential_env_names();
    keys.extend(
        [
            "OPENAI_API_KEY",
            "AWS_PROFILE",
            "HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY",
            "HARN_SECRET_PROVIDERS",
            "BURIN_EVAL_ENV_FILE",
            "BURIN_EVAL_DOTENV_PATH",
            "HARN_PROJECT_ROOT",
            "BURIN_HOME",
            "BURIN_TUI_CONFIG_DIR",
            "BURIN_HARN_BINARY",
        ]
        .map(str::to_owned),
    );
    let names: Vec<&str> = keys.iter().map(String::as_str).collect();
    let guard = burin_tui_util::test_env::EnvGuard::new(&names);
    guard.set("HARN_SECRET_PROVIDERS", "env");
    guard
}

#[test]
#[cfg(unix)]
fn native_non_utf8_environment_is_omitted_from_engine_and_child_capture() {
    use std::os::unix::ffi::OsStringExt;
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_TEST_NON_UTF8_CAPTURE",
        "BURIN_TEST_CAPTURE_WITNESS",
    ]);
    guard.set(
        "BURIN_TEST_NON_UTF8_CAPTURE",
        std::ffi::OsString::from_vec(vec![0xff]),
    );
    guard.set("BURIN_TEST_CAPTURE_WITNESS", "nonnull-capture");
    let root = tempfile::tempdir().unwrap();
    let launch = crate::PreparedEngineLaunch::capture(
        &crate::EngineConfig::default().without_provider_credentials(),
        root.path(),
    )
    .unwrap();
    let policy = launch
        .launcher
        .launch(
            harn_vm::security::EnvironmentPolicyKind::Inherited,
            Vec::new(),
        )
        .unwrap();
    let engine = harn_vm::security::resolve_env(&policy, &|_| None, &|_, _| None).unwrap();
    let mut command = Command::new("harn");
    command.current_dir(root.path());
    let child = contained_spec(&command, LaunchCredentials::Inherited).unwrap();
    for env in [&engine, &child.env] {
        assert_eq!(
            env.get("BURIN_TEST_CAPTURE_WITNESS").map(String::as_str),
            Some("nonnull-capture")
        );
        assert!(!env.contains_key("BURIN_TEST_NON_UTF8_CAPTURE"));
    }
    assert_eq!(
        std::env::var_os("BURIN_TEST_NON_UTF8_CAPTURE").unwrap(),
        std::ffi::OsString::from_vec(vec![0xff])
    );
}

#[test]
fn ordinary_connector_status_does_not_open_a_model_secret_backend() {
    let guard = isolated_inputs();
    let storage = burin_tui_util::test_env::EnvGuard::new(&["BURIN_SKIP_KEYCHAIN"]);
    storage.set("BURIN_SKIP_KEYCHAIN", "1");
    guard.set("OPENAI_API_KEY", "synthetic-ordinary-child-key");
    guard.set("AWS_PROFILE", "synthetic-ordinary-child-profile");
    let root = tempfile::tempdir().unwrap();
    let mut command = Command::new("harn");
    command
        .current_dir(root.path())
        .args(["connect", "status", "--json"])
        .env("HARN_SECRET_PROVIDERS", "env,keyring")
        .env("BURIN_TEST_CAPTURE_WITNESS", "connector-status");
    let ordinary = contained_spec(&command, LaunchCredentials::Inherited).unwrap();
    assert_eq!(
        ordinary
            .env
            .get("BURIN_TEST_CAPTURE_WITNESS")
            .map(String::as_str),
        Some("connector-status")
    );
    assert!(!ordinary.env.contains_key("OPENAI_API_KEY"));
    assert!(!ordinary.env.contains_key("AWS_PROFILE"));
    let refusal = contained_spec(&command, LaunchCredentials::Resolved)
        .expect_err("a model child must refuse the disabled durable backend");
    assert!(
        refusal
            .to_string()
            .contains("system secret storage is disabled"),
        "an actual model child still refuses the disabled durable backend"
    );
}

#[test]
#[cfg(unix)]
fn automatic_connector_status_runs_without_durable_store_authority() {
    use std::os::unix::fs::PermissionsExt;
    const FIXTURE_ENV: &str = "BURIN_TEST_AUTOMATIC_CONNECTOR_RUNNER";
    if std::env::var_os(FIXTURE_ENV).is_none() {
        let output = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "harn_child::tests::automatic_connector_status_runs_without_durable_store_authority", "--nocapture"])
            .env(FIXTURE_ENV, "1")
            .output().unwrap();
        assert!(
            output.status.success(),
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(
            String::from_utf8_lossy(&output.stdout).contains("automatic-startup-env-only-reached")
        );
        return;
    }
    let _guardian = harn_hostlib::process::owner_death::install_guardian_reexec_args([
        "--exact",
        "harn_child::tests::model_helper_guardian_fixture",
        "--nocapture",
    ]);
    let guard = isolated_inputs();
    let store = burin_tui_util::test_env::EnvGuard::new(&[
        "HARN_SECRET_FILE_PATH",
        "HARN_SECRET_NAMESPACE",
    ]);
    let root = tempfile::tempdir().unwrap();
    let binary = root.path().join("status-fixture");
    std::fs::write(&binary, r#"#!/bin/sh
test "$HARN_SECRET_PROVIDERS" = env || exit 77
test -z "$HARN_SECRET_FILE_PATH$HARN_SECRET_NAMESPACE$OPENAI_API_KEY" || exit 78
printf '%s\n' '{"schema_version":1,"connectors":[{"id":"github","installed":true,"usable":false,"status":"missing_auth","missing_secrets":["fixture/token"],"service":{"name":"GitHub","description":"Fixture","operations":[]}}]}'
"#).unwrap();
    std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o755)).unwrap();
    guard.set("BURIN_HARN_BINARY", &binary);
    guard.set("BURIN_HOME", root.path());
    burin_tui_util::workspace_trust::declare_trusted_for_run(&root.path().to_string_lossy());
    guard.set("HARN_SECRET_PROVIDERS", "env,keyring");
    guard.set("OPENAI_API_KEY", "synthetic-withheld-key");
    store.set("HARN_SECRET_FILE_PATH", root.path().join("unselected"));
    store.set("HARN_SECRET_NAMESPACE", "unselected-namespace");
    // Harn's guardian re-exec test filter is thread-local. The real startup
    // resolver dispatches on a worker, so install its test entry point there.
    struct FixtureRunner;
    impl ChildRunner for FixtureRunner {
        fn run(
            &self,
            command: &mut Command,
            timeout: Option<Duration>,
            credentials: LaunchCredentials,
        ) -> io::Result<Output> {
            let _guardian = harn_hostlib::process::owner_death::install_guardian_reexec_args([
                "--exact",
                "harn_child::tests::model_helper_guardian_fixture",
                "--nocapture",
            ]);
            ContainedChildRunner.run(command, timeout, credentials)
        }
        fn spawn_streaming(
            &self,
            command: &mut Command,
            credentials: LaunchCredentials,
        ) -> io::Result<Box<dyn StreamingChild>> {
            let _guardian = harn_hostlib::process::owner_death::install_guardian_reexec_args([
                "--exact",
                "harn_child::tests::model_helper_guardian_fixture",
                "--nocapture",
            ]);
            ContainedChildRunner.spawn_streaming(command, credentials)
        }
    }
    burin_tui_util::harn_driver::install_child_runner(std::sync::Arc::new(FixtureRunner));
    let report = burin_tui_util::connectors::fetch_status(
        root.path().to_str().unwrap(),
        burin_tui_util::connectors::StatusPurpose::Automatic,
    )
    .expect("actual automatic status must reach the env-only child");
    assert_eq!(report.connectors.len(), 1);
    assert_eq!(
        report.connectors[0].status,
        burin_tui_util::connectors::ConnectorHealth::Unknown
    );
    assert!(!report.connectors[0].usable);
    assert!(report.connectors[0].missing_secrets.is_empty());
    let (admitted, facts, unavailable) =
        burin_tui_util::connected_services::resolve_admitted_with_services(
            root.path().to_str().unwrap(),
        );
    assert!(admitted.is_empty());
    assert_eq!(facts, serde_json::json!({}));
    assert_eq!(unavailable[0]["id"], "github");
    assert_eq!(unavailable[0]["status"], "unknown");
    assert!(
        burin_tui_util::connectors::fetch_status(
            root.path().to_str().unwrap(),
            burin_tui_util::connectors::StatusPurpose::Explicit,
        )
        .is_err(),
        "the fixture refuses the explicit keyring chain, proving purpose matters"
    );
    println!("automatic-startup-env-only-reached");
}

#[test]
#[cfg(unix)]
fn ordinary_child_executes_without_ambient_secret_store_authority() {
    let _guardian = harn_hostlib::process::owner_death::install_guardian_reexec_args([
        "--exact",
        "harn_child::tests::model_helper_guardian_fixture",
        "--nocapture",
    ]);
    let guard = isolated_inputs();
    let store = burin_tui_util::test_env::EnvGuard::new(&[
        "HARN_SECRET_FILE_PATH",
        "HARN_SECRET_NAMESPACE",
    ]);
    let root = tempfile::tempdir().unwrap();
    guard.set("HARN_SECRET_PROVIDERS", "env,keyring");
    guard.set("OPENAI_API_KEY", "synthetic-withheld-key");
    store.set(
        "HARN_SECRET_FILE_PATH",
        root.path().join("unselected-store"),
    );
    store.set("HARN_SECRET_NAMESPACE", "unselected-namespace");
    let mut command = Command::new("/bin/sh");
    command.current_dir(root.path()).args([
        "-c",
        "printf 'chain=%s\\nfile=%s\\nnamespace=%s\\nauth=%s\\n' \"$HARN_SECRET_PROVIDERS\" \"${HARN_SECRET_FILE_PATH:+present}\" \"${HARN_SECRET_NAMESPACE:+present}\" \"${OPENAI_API_KEY:+present}\"",
    ]);
    let output = ContainedChildRunner
        .run(
            &mut command,
            Some(Duration::from_secs(10)),
            LaunchCredentials::Inherited,
        )
        .unwrap();
    assert!(output.status.success());
    let output = String::from_utf8(output.stdout).unwrap();
    assert!(
        output.ends_with("chain=env\nfile=\nnamespace=\nauth=\n"),
        "{output}"
    );
}

#[test]
fn connector_store_refuses_missing_empty_or_unknown_selection() {
    let guard = isolated_inputs();
    guard.set("HARN_SECRET_PROVIDERS", "env,keyring");
    let root = tempfile::tempdir().unwrap();
    for selected in [
        None,
        Some(""),
        Some(", ,"),
        Some("not-a-provider"),
        Some("file"),
    ] {
        let mut command = Command::new("harn");
        command.current_dir(root.path());
        if let Some(selected) = selected {
            command.env("HARN_SECRET_PROVIDERS", selected);
        }
        assert!(
            contained_spec(&command, LaunchCredentials::ConnectorStore).is_err(),
            "missing or invalid explicit store must not fall back to ambient authority"
        );
    }
}

#[test]
#[cfg(unix)]
fn connector_store_preserves_actual_private_file_write_and_streamed_read() {
    let _guardian = harn_hostlib::process::owner_death::install_guardian_reexec_args([
        "--exact",
        "harn_child::tests::model_helper_guardian_fixture",
        "--nocapture",
    ]);
    let guard = isolated_inputs();
    guard.set("HARN_SECRET_PROVIDERS", "env,keyring");
    guard.set("OPENAI_API_KEY", "synthetic-model-key-withheld");
    let root = tempfile::tempdir().unwrap();
    let binary = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Sources/BurinCore/Resources/bin/harn")
        .canonicalize()
        .expect("normal worktree setup installs the published Harn artifact");
    let store = root.path().join("isolated-store").join("credentials.json");
    let input = root.path().join("fixture-key.txt");
    std::fs::write(&input, "synthetic-connector-fixture-only").unwrap();
    let mut write = Command::new(&binary);
    write
        .current_dir(root.path())
        .args([
            "connect",
            "api-key",
            "--connector",
            "fixture",
            "--secret-id",
            "fixture/token",
            "--value-file",
        ])
        .arg(&input)
        .arg("--json")
        .env("HARN_SECRET_PROVIDERS", "file")
        .env("HARN_SECRET_FILE_PATH", &store);
    let refused = ContainedChildRunner
        .run(
            &mut write,
            Some(Duration::from_secs(10)),
            LaunchCredentials::Inherited,
        )
        .unwrap();
    assert!(
        !refused.status.success(),
        "ordinary misclassification must not persist a credential"
    );
    assert!(!store.exists());
    let admitted = ContainedChildRunner
        .run(
            &mut write,
            Some(Duration::from_secs(10)),
            LaunchCredentials::ConnectorStore,
        )
        .unwrap();
    assert!(
        admitted.status.success(),
        "intentional file-store write failed: {}",
        String::from_utf8_lossy(&admitted.stderr)
    );
    assert!(store.exists());
    let mut read = Command::new(&binary);
    read.current_dir(root.path())
        .args(["connect", "--list", "--json"])
        .env("HARN_SECRET_PROVIDERS", "file")
        .env("HARN_SECRET_FILE_PATH", &store);
    let spec = contained_spec(&read, LaunchCredentials::ConnectorStore).unwrap();
    assert_eq!(spec.env["HARN_SECRET_PROVIDERS"], "file");
    assert_eq!(spec.env["HARN_SECRET_FILE_PATH"], store.to_str().unwrap());
    assert!(!spec.env.contains_key("OPENAI_API_KEY"));
    let mut child = ContainedChildRunner
        .spawn_streaming(&mut read, LaunchCredentials::ConnectorStore)
        .unwrap();
    let mut output = String::new();
    child
        .take_stdout()
        .unwrap()
        .read_to_string(&mut output)
        .unwrap();
    assert!(child.wait().unwrap().success());
    assert!(
        output.contains("\"fixture/token\""),
        "actual persisted connector index must be nonempty"
    );
    assert!(!output.contains("synthetic-connector-fixture-only"));
}

#[test]
fn independent_model_children_use_each_commands_project_credentials() {
    let guard = isolated_inputs();
    let home = tempfile::tempdir().unwrap();
    guard.set("BURIN_HOME", home.path());
    guard.set("BURIN_TUI_CONFIG_DIR", home.path());
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    for root in [&a, &b] {
        burin_tui_util::workspace_trust::declare_trusted_for_run(&root.path().to_string_lossy());
    }
    std::fs::write(
        a.path().join(".env"),
        "OPENAI_API_KEY=synthetic-project-a\nAWS_PROFILE=synthetic-profile-a\n",
    )
    .unwrap();
    std::fs::write(
        b.path().join(".env"),
        "OPENAI_API_KEY=synthetic-project-b\nAWS_PROFILE=synthetic-profile-b\n",
    )
    .unwrap();
    let mut command_a = Command::new("harn");
    command_a
        .current_dir(a.path())
        .args(["run", "title-gen.harn"]);
    let first = contained_spec(&command_a, LaunchCredentials::Resolved).unwrap();
    let mut command_b = Command::new("harn");
    command_b
        .current_dir(b.path())
        .args(["run", "notification-summary.harn"]);
    let second = contained_spec(&command_b, LaunchCredentials::Resolved).unwrap();
    let again = contained_spec(&command_a, LaunchCredentials::Resolved).unwrap();
    assert!(first
        .env
        .get("OPENAI_API_KEY")
        .is_some_and(|value| value == "synthetic-project-a"));
    assert!(second
        .env
        .get("OPENAI_API_KEY")
        .is_some_and(|value| value == "synthetic-project-b"));
    assert!(again
        .env
        .get("OPENAI_API_KEY")
        .is_some_and(|value| value == "synthetic-project-a"));
    assert_eq!(
        first.env.get("AWS_PROFILE").map(String::as_str),
        Some("synthetic-profile-a")
    );
    assert_eq!(
        second.env.get("AWS_PROFILE").map(String::as_str),
        Some("synthetic-profile-b")
    );
    let ordinary = contained_spec(&command_a, LaunchCredentials::Inherited).unwrap();
    assert!(!ordinary.env.contains_key("OPENAI_API_KEY"));
    assert!(!ordinary.env.contains_key("AWS_PROFILE"));
    assert!(std::env::var_os("OPENAI_API_KEY").is_none());
    assert!(first
        .args
        .iter()
        .all(|argument| !argument.contains("synthetic-project-a")));
    assert_eq!(first.env_mode, EnvMode::Replace);
}

#[test]
fn ordinary_children_stage_command_overrides_before_scrubbing() {
    let guard = isolated_inputs();
    let root = tempfile::tempdir().unwrap();
    guard.set("OPENAI_API_KEY", "synthetic-ambient");
    guard.set(
        "HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY",
        "synthetic-ambient-payload",
    );
    let mut command = Command::new("harn");
    command
        .current_dir(root.path())
        .env("OPENAI_API_KEY", "synthetic-command")
        .env(
            "HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY",
            "synthetic-command-payload",
        );
    let ordinary = contained_spec(&command, LaunchCredentials::Inherited).unwrap();
    assert!(!ordinary.env.contains_key("OPENAI_API_KEY"));
    assert!(!ordinary
        .env
        .contains_key("HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY"));
    assert!(ordinary
        .env
        .values()
        .all(|value| !value.contains("synthetic-ambient") && !value.contains("synthetic-command")));
    let model = contained_spec(&command, LaunchCredentials::Resolved).unwrap();
    assert!(model
        .env
        .get("OPENAI_API_KEY")
        .is_some_and(|value| value == "synthetic-command"));
    burin_tui_util::test_env::assert_key(
        std::env::var("OPENAI_API_KEY").unwrap(),
        "synthetic-ambient",
        "the environment of a model child",
    );
}

#[test]
fn command_override_and_removal_follow_the_native_platforms_casing() {
    let guard = isolated_inputs();
    let root = tempfile::tempdir().unwrap();
    guard.set("OPENAI_API_KEY", "synthetic-exported");
    std::fs::write(
        root.path().join(".env"),
        "OPENAI_API_KEY=synthetic-dotenv\n",
    )
    .unwrap();
    let mut override_command = Command::new("harn");
    override_command
        .current_dir(root.path())
        .env("openai_api_key", "synthetic-lower-command");
    let overridden = contained_spec(&override_command, LaunchCredentials::Resolved).unwrap();
    if cfg!(windows) {
        assert!(overridden
            .env
            .values()
            .any(|value| value == "synthetic-lower-command"));
        assert!(overridden
            .env
            .values()
            .all(|value| value != "synthetic-exported"));
    } else {
        assert!(overridden
            .env
            .get("OPENAI_API_KEY")
            .is_some_and(|value| value == "synthetic-exported"));
        burin_tui_util::test_env::assert_key(
            overridden.env.get("openai_api_key").map(String::as_str),
            Some("synthetic-lower-command"),
            "the environment of a model child",
        );
    }
    let mut removal = Command::new("harn");
    removal
        .current_dir(root.path())
        .env_remove("openai_api_key");
    let removed = contained_spec(&removal, LaunchCredentials::Resolved).unwrap();
    if cfg!(windows) {
        assert!(removed
            .env
            .keys()
            .all(|name| !name.eq_ignore_ascii_case("OPENAI_API_KEY")));
    } else {
        assert!(removed
            .env
            .get("OPENAI_API_KEY")
            .is_some_and(|value| value == "synthetic-exported"));
        assert!(!removed.env.contains_key("openai_api_key"));
    }
    removal.env_remove("OPENAI_API_KEY");
    let removed = contained_spec(&removal, LaunchCredentials::Resolved).unwrap();
    assert!(
        !removed.env.contains_key("OPENAI_API_KEY"),
        "an explicit removal also withholds project dotenv fallback"
    );
}

#[test]
fn active_model_children_use_only_exposed_values_and_refuse_unbound_references() {
    let guard = isolated_inputs();
    guard.set("OPENAI_API_KEY", "synthetic-unrelated-ambient");
    for (value, allowed) in [
        ("synthetic-admitted-child", true),
        ("harn-secret://captured/auth", false),
    ] {
        let launcher = harn_vm::security::LauncherEnvironment::from_snapshot(BTreeMap::from([(
            "OPENAI_API_KEY".into(),
            value.into(),
        )]));
        let policy = launcher
            .launch(
                harn_vm::security::EnvironmentPolicyKind::Granted,
                vec![crate::run_authority::session_grant_spec(
                    "OPENAI_API_KEY",
                    &[],
                )],
            )
            .unwrap();
        let scope =
            harn_vm::security::session_environment::declare_session_environment_if_absent(policy);
        let command = Command::new("harn");
        let result = contained_spec(&command, LaunchCredentials::Resolved);
        if allowed {
            burin_tui_util::test_env::assert_key(
                result
                    .unwrap()
                    .env
                    .get("OPENAI_API_KEY")
                    .map(String::as_str),
                Some(value),
                "the environment of a model child",
            );
        } else {
            assert!(result
                .err()
                .unwrap()
                .to_string()
                .contains("explicit provider boundary"));
        }
        drop(scope);
    }
    burin_tui_util::test_env::assert_key(
        std::env::var("OPENAI_API_KEY").unwrap(),
        "synthetic-unrelated-ambient",
        "the environment of a model child",
    );
}

#[test]
fn active_session_children_keep_the_existing_policy_and_refuse_override_widening() {
    let _guard = isolated_inputs();
    let launcher = harn_vm::security::LauncherEnvironment::from_snapshot(BTreeMap::from([
        ("OPENAI_API_KEY".into(), "synthetic-in-process".into()),
        ("SESSION_MARKER".into(), "admitted-marker".into()),
    ]));
    let key = "OPENAI_API_KEY".to_string();
    let marker = "SESSION_MARKER".to_string();
    let policy = launcher
        .launch(
            harn_vm::security::EnvironmentPolicyKind::Granted,
            vec![
                crate::run_authority::session_grant_spec(&key, std::slice::from_ref(&key)),
                crate::run_authority::session_grant_spec(&marker, &[]),
            ],
        )
        .unwrap();
    let _scope =
        harn_vm::security::session_environment::declare_session_environment_if_absent(policy);
    let mut command = Command::new("harn");
    let spec = contained_spec(&command, LaunchCredentials::Resolved).unwrap();
    assert!(
        !spec.env.contains_key("OPENAI_API_KEY"),
        "a model-child request cannot widen an active in-process-only grant"
    );
    assert_eq!(
        spec.env.get("SESSION_MARKER").map(String::as_str),
        Some("admitted-marker")
    );
    command.env("OPENAI_API_KEY", "synthetic-command");
    let error = contained_spec(&command, LaunchCredentials::Resolved)
        .err()
        .unwrap();
    assert!(error
        .to_string()
        .contains("outside its active session environment"));
    assert!(harn_vm::security::session_environment::current_session_environment().is_some());
}
