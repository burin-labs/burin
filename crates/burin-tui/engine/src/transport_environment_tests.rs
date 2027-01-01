use super::SessionEnvironmentDeclaration;

#[tokio::test]
async fn named_environment_source_resolves_captured_credentials_without_exporting_them() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&["BURIN_SKIP_KEYCHAIN"]);
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    let root = tempfile::tempdir().unwrap();
    let configuration = root.path().join("inputs.json");
    burin_tui_durable_file::replace_json(
        &configuration,
        &serde_json::json!({"inputs":[{
            "input":{"name":"SERVICE_KEY"},
            "source":{"kind":"environment","name":"OPENAI_API_KEY"}
        }]}),
    )
    .unwrap();
    let launcher =
        harn_vm::security::LauncherEnvironment::from_snapshot(std::collections::BTreeMap::from([
            (
                "OPENAI_API_KEY".into(),
                "captured-named-input-canary".into(),
            ),
            ("HARN_SECRET_PROVIDERS".into(), "env".into()),
        ]));
    let launch = super::PreparedEngineLaunch::from_launcher(
        &crate::EngineConfig::default(),
        root.path(),
        launcher,
    )
    .unwrap();
    let manager = burin_tui_host::session_inputs::SessionInputManager::new(None, None);
    let launch = launch
        .with_session_inputs(&manager, &configuration, 0)
        .await
        .unwrap();
    let frames = manager.private_control_frames("execution", 0).unwrap();
    let mut frame: serde_json::Value = serde_json::from_str(&frames[0]).unwrap();
    let mut inputs = harn_vm::session_inputs::SessionInputs::default();
    inputs
        .apply_private_snapshot(
            serde_json::from_value(frame["command"]["snapshot"].take()).unwrap(),
            0,
        )
        .unwrap();
    assert_eq!(
        inputs
            .with_value(
                "SERVICE_KEY",
                harn_vm::session_inputs::InputUse::Command,
                0,
                str::to_owned
            )
            .unwrap(),
        "captured-named-input-canary"
    );
    let session = launch
        .launcher
        .launch(
            harn_vm::security::EnvironmentPolicyKind::Granted,
            vec![crate::run_authority::session_grant_spec(
                "OPENAI_API_KEY",
                &["OPENAI_API_KEY".into()],
            )],
        )
        .unwrap();
    let child = harn_vm::security::resolve_env(&session, &|_| None, &|_, _| None).unwrap();
    assert!(!child
        .values()
        .any(|value| value == "captured-named-input-canary"));
    let _scope =
        harn_vm::security::session_environment::declare_session_environment_if_absent(session);
    let resolved =
        harn_vm::secrets::with_active_secret_provider(launch.provider_credentials, async {
            harn_vm::llm::resolve_api_key("openai")
        })
        .await
        .unwrap();
    assert_eq!(resolved, "captured-named-input-canary");
}

#[test]
fn late_runtime_projection_preserves_captured_provider_and_project_inputs() {
    let captured = std::collections::BTreeMap::from([
        (
            "OPENAI_API_KEY".into(),
            "harn-secret://captured/auth".into(),
        ),
        ("AWS_PROFILE".into(), "captured-sdk-profile".into()),
        ("HARN_PROJECT_ROOT".into(), "/captured/project".into()),
        (
            crate::llm_mock::REPLAY_PATH_ENV.into(),
            "/captured/replay.jsonl".into(),
        ),
    ]);
    let launch = super::PreparedEngineLaunch {
        project_root: std::path::PathBuf::from("/captured/project"),
        launcher: harn_vm::security::LauncherEnvironment::from_snapshot(captured.clone()),
        provider_credentials: None,
        github_login: None,
    }
    .with_runtime_projection(super::EngineRuntimeProjection {
        state_dir: "/selected/state".into(),
        run_dir: Some("/selected/runs".into()),
        harness: "selected-harness".into(),
        command_steering_mode: "selected-steering".into(),
    });
    let policy = launch
        .launcher
        .launch(
            harn_vm::security::EnvironmentPolicyKind::Inherited,
            Vec::new(),
        )
        .unwrap();
    let env = crate::provider_credentials::captured_host_inputs(&policy).unwrap();
    for (name, value) in captured {
        assert_eq!(env.get(&name), Some(&value));
    }
    for (name, value) in [
        ("HARN_STATE_DIR", "/selected/state"),
        ("HARN_RUN_DIR", "/selected/runs"),
        ("HARN_HARNESS", "selected-harness"),
        ("BURIN_COMMAND_STEERING_MODE", "selected-steering"),
    ] {
        assert_eq!(env.get(name).map(String::as_str), Some(value));
    }
}

#[test]
fn wrapper_neutralisation_changes_only_the_selected_launch_snapshot() {
    let names = crate::compiler_wrapper::WRAPPER_DISABLE_ENV;
    let guard = burin_tui_util::test_env::EnvGuard::new(&names);
    guard.set("RUSTC_WRAPPER", "later-operator-wrapper");
    guard.remove("CARGO_BUILD_RUSTC_WRAPPER");
    let launch = super::PreparedEngineLaunch {
        project_root: std::path::PathBuf::from("/private/fixture"),
        launcher: harn_vm::security::LauncherEnvironment::from_snapshot(
            std::collections::BTreeMap::from([("RUSTC_WRAPPER".into(), "captured-wrapper".into())]),
        ),
        provider_credentials: None,
        github_login: None,
    };
    let disabled = launch.clone().neutralise_compiler_wrapper();
    let session = disabled
        .launcher
        .launch(
            harn_vm::security::EnvironmentPolicyKind::Inherited,
            Vec::new(),
        )
        .unwrap();
    for name in names {
        assert_eq!(
            harn_vm::security::lookup_env(&session, name, &|_| None, &|_, _| None)
                .unwrap()
                .as_deref(),
            Some("")
        );
    }
    let unchanged = launch
        .launcher
        .launch(
            harn_vm::security::EnvironmentPolicyKind::Inherited,
            Vec::new(),
        )
        .unwrap();
    assert_eq!(
        harn_vm::security::lookup_env(&unchanged, "RUSTC_WRAPPER", &|_| None, &|_, _| None)
            .unwrap()
            .as_deref(),
        Some("captured-wrapper")
    );
    assert!(harn_vm::security::lookup_env(
        &unchanged,
        "CARGO_BUILD_RUSTC_WRAPPER",
        &|_| None,
        &|_, _| None
    )
    .unwrap()
    .is_none());
    assert_eq!(
        std::env::var("RUSTC_WRAPPER").unwrap(),
        "later-operator-wrapper"
    );
    assert!(std::env::var_os("CARGO_BUILD_RUSTC_WRAPPER").is_none());
}

#[test]
fn runtime_roots_use_the_captured_operator_inputs() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "HARN_STATE_DIR",
        "HARN_RUN_DIR",
        "HARN_HARNESS",
    ]);
    guard.set("HARN_STATE_DIR", "/later/state");
    guard.set("HARN_RUN_DIR", "/later/runs");
    guard.set("HARN_HARNESS", "later-harness");
    let launch = super::PreparedEngineLaunch {
        project_root: std::path::PathBuf::from("/private/fixture"),
        launcher: harn_vm::security::LauncherEnvironment::from_snapshot(
            std::collections::BTreeMap::from([
                ("HARN_STATE_DIR".into(), "/captured/state".into()),
                ("HARN_RUN_DIR".into(), "/captured/runs".into()),
                ("HARN_HARNESS".into(), "captured-harness".into()),
            ]),
        ),
        provider_credentials: None,
        github_login: None,
    };
    let roots = launch.runtime_roots().unwrap();
    assert_eq!(
        roots.state_dir.as_deref(),
        Some(std::ffi::OsStr::new("/captured/state"))
    );
    assert_eq!(
        roots.run_dir.as_deref(),
        Some(std::ffi::OsStr::new("/captured/runs"))
    );
    assert_eq!(roots.harness.as_deref(), Some("captured-harness"));
    assert_eq!(std::env::var("HARN_STATE_DIR").unwrap(), "/later/state");
}

#[test]
fn sdk_precedence_uses_the_captured_exports_instead_of_later_ambient_values() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "AWS_PROFILE",
        "BURIN_EVAL_ENV_FILE",
        "BURIN_EVAL_DOTENV_PATH",
    ]);
    let workspace = tempfile::tempdir().unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(&workspace.path().to_string_lossy());
    std::fs::write(
        workspace.path().join(".env"),
        "AWS_PROFILE=project-profile\n",
    )
    .unwrap();
    let snapshot = std::collections::BTreeMap::from([
        ("PATH".to_string(), std::env::var("PATH").unwrap()),
        ("AWS_PROFILE".to_string(), "captured-export".to_string()),
    ]);
    guard.set("AWS_PROFILE", "later-export");
    for (captured, expected) in [
        (snapshot.clone(), "captured-export"),
        (
            snapshot
                .into_iter()
                .filter(|(key, _)| key != "AWS_PROFILE")
                .collect(),
            "project-profile",
        ),
        (
            std::collections::BTreeMap::from([("AWS_PROFILE".to_string(), " \t".to_string())]),
            "project-profile",
        ),
    ] {
        let launcher = super::launcher_environment_from_snapshot(
            &crate::EngineConfig::default(),
            workspace.path(),
            captured,
        )
        .unwrap();
        let session = launcher
            .launch(harn_vm::security::EnvironmentPolicyKind::Inherited, vec![])
            .unwrap();
        let environment = crate::provider_credentials::captured_host_inputs(&session).unwrap();
        assert_eq!(
            environment.get("AWS_PROFILE").map(String::as_str),
            Some(expected)
        );
    }
    assert_eq!(std::env::var("AWS_PROFILE").unwrap(), "later-export");
}

#[test]
fn overlapping_engine_snapshots_keep_workspace_and_replay_inputs_isolated() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "HARN_PROJECT_ROOT",
        crate::llm_mock::REPLAY_PATH_ENV,
    ]);
    let first = tempfile::tempdir().unwrap();
    let second = tempfile::tempdir().unwrap();
    let first_replay = first.path().join("first.jsonl");
    let second_replay = second.path().join("second.jsonl");
    let config = |path| crate::EngineConfig {
        llm_mock: crate::llm_mock::Mode::Replay(path),
        ..crate::EngineConfig::default().without_provider_credentials()
    };
    let first_launcher =
        super::launcher_environment(&config(first_replay.clone()), first.path()).unwrap();
    let second_launcher =
        super::launcher_environment(&config(second_replay.clone()), second.path()).unwrap();
    // A later start or an unrelated ambient change cannot change either capture.
    guard.set("HARN_PROJECT_ROOT", "unrelated-workspace");
    guard.set(crate::llm_mock::REPLAY_PATH_ENV, "unrelated-replay");
    for (launcher, root, replay) in [
        (first_launcher, first.path(), first_replay),
        (second_launcher, second.path(), second_replay),
    ] {
        let session = launcher
            .launch(harn_vm::security::EnvironmentPolicyKind::Inherited, vec![])
            .unwrap();
        let environment =
            harn_vm::security::resolve_env(&session, &|_| None, &|_, _| None).unwrap();
        assert_eq!(
            environment.get("HARN_PROJECT_ROOT").unwrap(),
            root.to_str().unwrap()
        );
        assert_eq!(
            environment.get(crate::llm_mock::REPLAY_PATH_ENV).unwrap(),
            replay.to_str().unwrap()
        );
    }
    assert_eq!(
        std::env::var("HARN_PROJECT_ROOT").unwrap(),
        "unrelated-workspace"
    );
    assert_eq!(
        std::env::var(crate::llm_mock::REPLAY_PATH_ENV).unwrap(),
        "unrelated-replay"
    );
}

#[test]
fn externally_configured_replay_remains_in_the_launcher_snapshot() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[crate::llm_mock::REPLAY_PATH_ENV]);
    guard.set(crate::llm_mock::REPLAY_PATH_ENV, "external-replay.jsonl");
    let workspace = tempfile::tempdir().unwrap();
    let launcher = super::launcher_environment(
        &crate::EngineConfig::default().without_provider_credentials(),
        workspace.path(),
    )
    .unwrap();
    let session = launcher
        .launch(harn_vm::security::EnvironmentPolicyKind::Inherited, vec![])
        .unwrap();
    let environment = harn_vm::security::resolve_env(&session, &|_| None, &|_, _| None).unwrap();
    assert_eq!(
        environment
            .get(crate::llm_mock::REPLAY_PATH_ENV)
            .map(String::as_str),
        Some("external-replay.jsonl")
    );
}

#[tokio::test(flavor = "current_thread")]
async fn launcher_snapshot_admits_the_engine_workspace_and_refuses_a_missing_source() {
    use crate::{
        await_response, initialize_params, AcpClientTransport, ChannelTransport, EngineConfig,
        LocalHostResponder, Transport,
    };
    use harn_serve::adapters::acp::AcpSessionEnvironmentConfig;
    use harn_vm::security::EnvironmentPolicyKind;
    use std::time::Duration;

    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_HOME",
        "HARN_PROJECT_ROOT",
        "HARN_STATE_DIR",
        "HARN_SESSION_STORE_ROOT",
        "BURIN_TEST_MISSING_LAUNCHER_SOURCE",
    ]);
    let home = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    guard.set("BURIN_HOME", home.path());
    assert!(std::env::var_os("HARN_PROJECT_ROOT").is_none());
    let root = workspace.path().canonicalize().unwrap();
    let cwd = root.to_str().unwrap();
    let mut transport = ChannelTransport::spawn_with_config_and_environment(
        None,
        EngineConfig::default()
            .without_provider_credentials()
            .with_project_root(cwd),
        SessionEnvironmentDeclaration::Granted {
            admitted: vec!["HARN_PROJECT_ROOT".into()],
            in_process: vec![],
        },
    )
    .unwrap();
    let mut frames = transport.take_frames().unwrap();
    let responder = LocalHostResponder::new();
    let deadline = Duration::from_secs(30);
    let initialize = transport
        .request("initialize", initialize_params())
        .unwrap();
    await_response(&mut frames, &transport, &responder, initialize, deadline)
        .await
        .unwrap();
    let policy = AcpSessionEnvironmentConfig {
        kind: EnvironmentPolicyKind::Granted,
        grants: vec![crate::run_authority::session_grant_spec(
            "HARN_PROJECT_ROOT",
            &[],
        )],
    };
    let request = transport
        .request(
            "session/new",
            crate::run_authority::session_new_params_with_environment(cwd, &policy),
        )
        .unwrap();
    let admitted = await_response(&mut frames, &transport, &responder, request, deadline)
        .await
        .unwrap();
    assert!(
        admitted["sessionId"]
            .as_str()
            .is_some_and(|id| !id.is_empty()),
        "actual session admission: {admitted}"
    );
    let missing = AcpSessionEnvironmentConfig {
        kind: EnvironmentPolicyKind::Granted,
        grants: vec![crate::run_authority::session_grant_spec(
            "BURIN_TEST_MISSING_LAUNCHER_SOURCE",
            &[],
        )],
    };
    let request = transport
        .request(
            "session/new",
            crate::run_authority::session_new_params_with_environment(cwd, &missing),
        )
        .unwrap();
    let refused = await_response(&mut frames, &transport, &responder, request, deadline)
        .await
        .unwrap_err();
    assert!(
        refused
            .to_string()
            .contains("environment_policy.source_variable_missing"),
        "the immutable launcher must refuse absent grants: {refused}"
    );
    transport.shutdown().unwrap();
}

#[test]
fn engine_thread_uses_one_grant_owner_for_overlapping_runtime_and_provider_names() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_HOME",
        "LOCAL_LLM_BASE_URL",
        "HARN_INFERENCE_BOUNDARY_JSON",
    ]);
    let home = tempfile::tempdir().unwrap();
    guard.set("BURIN_HOME", home.path());
    guard.set("LOCAL_LLM_BASE_URL", "http://127.0.0.1:12345");
    guard.set(
        "HARN_INFERENCE_BOUNDARY_JSON",
        r#"{"reach":"any_hosted","allow_training_discounts":true}"#,
    );
    let previous = harn_vm::stdlib::process::current_session_environment();
    let result = std::panic::catch_unwind(|| {
        let environment = SessionEnvironmentDeclaration::Granted {
            admitted: vec![
                "LOCAL_LLM_BASE_URL".into(),
                "LOCAL_LLM_BASE_URL".into(),
                "HARN_INFERENCE_BOUNDARY_JSON".into(),
            ],
            in_process: vec!["LOCAL_LLM_BASE_URL".into()],
        }
        .resolve(&super::PreparedEngineLaunch {
            project_root: home.path().to_path_buf(),
            launcher: harn_vm::security::LauncherEnvironment::capture(),
            provider_credentials: None,
            github_login: None,
        })
        .unwrap()
        .0;
        harn_vm::stdlib::process::set_session_environment(Some(environment));
        let environment = harn_vm::stdlib::process::current_session_environment().unwrap();
        assert_eq!(
            environment
                .env_exposure_for("LOCAL_LLM_BASE_URL", &|_, _| None)
                .unwrap()
                .as_deref(),
            Some("http://127.0.0.1:12345")
        );
        assert_eq!(
            environment
                .env_exposure_for("HARN_INFERENCE_BOUNDARY_JSON", &|_, _| None)
                .unwrap(),
            Some(burin_tui_util::privacy_profile::PrivacyProfile::default().host_boundary_json())
        );
        let child = harn_vm::security::resolve_env(
            &environment,
            &|name| std::env::var(name).ok(),
            &|_, _| None,
        )
        .unwrap();
        assert!(
            child.contains_key("PATH"),
            "the child census must be nonempty"
        );
        assert!(!child.contains_key("LOCAL_LLM_BASE_URL"));
        assert!(!child.contains_key("HARN_INFERENCE_BOUNDARY_JSON"));
    });
    harn_vm::stdlib::process::set_session_environment(previous);
    result.unwrap();
}

/// What the Mac app puts into this program's environment for a folder that is
/// not trusted. `ProjectGitTests.swift` checks the app against the same file.
#[cfg(unix)]
#[test]
fn a_session_the_app_started_has_one_set_of_git_limits() {
    use std::collections::BTreeMap;
    use std::os::unix::fs::PermissionsExt;
    #[derive(serde::Deserialize)]
    struct Shared {
        repository: BTreeMap<String, String>,
        submodules: BTreeMap<String, String>,
        inherited: BTreeMap<String, String>,
        limits: BTreeMap<String, String>,
    }
    let shared: Shared = serde_json::from_str(include_str!(
        "../../../../test-fixtures/untrusted-folder-git-limits.json"
    ))
    .unwrap();
    let guard = burin_tui_util::test_env::isolated_git();
    let ledger = burin_tui_util::test_env::EnvGuard::new(&["BURIN_WORKSPACE_TRUST_PATH"]);
    let home = tempfile::tempdir().unwrap();
    ledger.set("BURIN_WORKSPACE_TRUST_PATH", home.path().join("trust.json"));
    let root = home.path().join("project");
    std::fs::create_dir(&root).unwrap();
    let setup = |args: &[&str]| {
        let status = std::process::Command::new("git")
            .current_dir(&root)
            .args(args)
            .status()
            .unwrap();
        assert!(status.success(), "{args:?}");
    };
    setup(&["init", "-q"]);
    for (key, value) in &shared.repository {
        setup(&["config", key, value]);
    }
    for (key, value) in &shared.submodules {
        setup(&["config", "--file", ".gitmodules", key, value]);
    }
    let helper = home.path().join("helper");
    let mark = home.path().join("ran");
    std::fs::write(&helper, format!("#!/bin/sh\n: > '{}'\n", mark.display())).unwrap();
    std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o755)).unwrap();
    setup(&["config", "core.fsmonitor", helper.to_str().unwrap()]);

    let git_settings = |environment: &BTreeMap<String, String>| {
        environment
            .iter()
            .filter(|(name, _)| name.contains("GIT_") && !name.contains("SYSTEM"))
            .filter(|(name, _)| !name.contains("GLOBAL"))
            .map(|(name, value)| (name.clone(), value.clone()))
            .collect::<BTreeMap<_, _>>()
    };
    // Every setting by its key, since the two sides list them in another order.
    let by_key = |environment: &BTreeMap<String, String>| {
        let count: usize = environment["GIT_CONFIG_COUNT"].parse().unwrap();
        let held = |name: String| {
            environment
                .get(&name)
                .unwrap_or_else(|| panic!("{name} does not reach the session"))
                .clone()
        };
        (0..count)
            .map(|index| {
                (
                    held(format!("GIT_CONFIG_KEY_{index}")),
                    held(format!("GIT_CONFIG_VALUE_{index}")),
                )
            })
            .collect::<BTreeMap<_, _>>()
    };
    // The person may also have exported nothing.
    for personal in [true, false] {
        let mut app: BTreeMap<String, String> = std::env::vars()
            .filter(|(name, _)| {
                ["PATH", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM"].contains(&name.as_str())
            })
            .collect();
        if personal {
            app.extend(shared.inherited.clone());
            app.extend(shared.limits.clone());
        } else {
            app.extend(shared.limits.iter().map(|(name, value)| {
                let moved = match name.rsplit_once('_') {
                    Some((stem, index)) if index.parse::<usize>().is_ok() => {
                        format!("{stem}_{}", index.parse::<usize>().unwrap() - 1)
                    }
                    _ => name.clone(),
                };
                let value = match name.as_str() {
                    "BURIN_GIT_READ_ONLY" => "0".to_string(),
                    "GIT_CONFIG_COUNT" => (value.parse::<usize>().unwrap() - 1).to_string(),
                    _ => value.clone(),
                };
                (moved, value)
            }));
        }
        let config = crate::EngineConfig {
            interactivity: crate::EngineInteractivity::Interactive,
            ..crate::EngineConfig::default().without_provider_credentials()
        };
        let launcher =
            super::launcher_environment_from_snapshot(&config, &root, app.clone()).unwrap();
        // The app names what the session may see before this program starts.
        let grants = app
            .keys()
            .map(|name| crate::run_authority::session_grant_spec(name, &[]))
            .collect();
        let session = launcher
            .launch(harn_vm::security::EnvironmentPolicyKind::Granted, grants)
            .unwrap();
        let environment =
            harn_vm::security::resolve_env(&session, &|_| None, &|_, _| None).unwrap();
        assert_eq!(by_key(&environment), by_key(&app));
        assert_eq!(
            git_settings(&environment).keys().collect::<Vec<_>>(),
            git_settings(&app).keys().collect::<Vec<_>>()
        );
        assert_eq!(
            environment["BURIN_GIT_READ_ONLY"],
            app["BURIN_GIT_READ_ONLY"]
        );

        let git = |environment: &BTreeMap<String, String>, args: &[&str]| {
            let output = std::process::Command::new("git")
                .current_dir(&root)
                .env_clear()
                .envs(environment)
                .args(args)
                .output()
                .unwrap();
            assert!(output.status.success(), "{args:?}: {output:?}");
            String::from_utf8(output.stdout).unwrap()
        };
        let name = if personal { "Person\n" } else { "\n" };
        git(&environment, &["status", "--porcelain"]);
        assert!(!mark.exists(), "the folder is not trusted yet");
        assert_eq!(
            git(&environment, &["config", "--default=", "user.name"]),
            name
        );

        // What `without_git_read_only_limits` in process-policy.harn does.
        let mut lifted = environment.clone();
        lifted.insert(
            "GIT_CONFIG_COUNT".into(),
            environment["BURIN_GIT_READ_ONLY"].clone(),
        );
        git(&lifted, &["status", "--porcelain"]);
        assert!(mark.exists(), "a trusted folder uses its own settings");
        assert_eq!(git(&lifted, &["config", "--default=", "user.name"]), name);
        std::fs::remove_file(&mark).unwrap();
    }
    drop(ledger);
    drop(guard);
}
