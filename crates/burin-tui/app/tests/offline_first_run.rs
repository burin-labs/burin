//! The compiler-free recorded example runs through the actual product pipeline.

use burin_tui_app::first_run::{self, DEMO_PROMPT};
use burin_tui_util::test_env::EnvGuard;
use serde_json::Value;

mod common;

const CATALOG_JSON: &str =
    include_str!("../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json");

/// Every place a provider key can come from, so a developer's own keys never
/// decide the result: each catalog key variable, the canonical `.env`
/// pointers, and the user-scope config directory that holds `~/.burin/.env`.
/// Declare them all on the guard (which clears them), then point the config
/// directory at an empty temp directory.
fn credential_source_names() -> Vec<String> {
    let catalog: Value = serde_json::from_str(CATALOG_JSON).unwrap();
    let mut names: Vec<String> = catalog["providers"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|provider| provider["auth"]["env"].as_array().into_iter().flatten())
        .filter_map(|name| name.as_str().map(str::to_owned))
        .collect();
    names.extend(
        [
            "BURIN_TUI_CONFIG_DIR",
            "BURIN_EVAL_ENV_FILE",
            "BURIN_EVAL_DOTENV_PATH",
            "BURIN_CREDENTIAL_STORE_PATH",
            "BURIN_SKIP_KEYCHAIN",
        ]
        .map(str::to_owned),
    );
    names
}

fn hermetic_guard(keys: &[&str], config_dir: &std::path::Path) -> EnvGuard {
    let mut all = credential_source_names();
    all.extend(keys.iter().map(|key| (*key).to_owned()));
    all.sort();
    all.dedup();
    let refs: Vec<&str> = all.iter().map(String::as_str).collect();
    let env = EnvGuard::new(&refs);
    env.set("BURIN_TUI_CONFIG_DIR", config_dir);
    env.set("BURIN_SKIP_KEYCHAIN", "1");
    env
}

#[test]
fn unavailable_automatic_local_route_offers_the_keyed_provider_default() {
    let project = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    let env = hermetic_guard(
        &[
            "BURIN_HOME",
            "BURIN_PROVIDER_CATALOG",
            "HARN_LLM_PROVIDER",
            "HARN_LLM_MODEL",
            "OLLAMA_HOST",
            "LOCAL_LLM_BASE_URL",
            "LLAMACPP_BASE_URL",
            "VLLM_BASE_URL",
            "MLX_BASE_URL",
            "BURIN_AUTO_START_LLAMACPP",
            "OPENAI_API_KEY",
        ],
        &home.path().join("config"),
    );
    let mut catalog: Value = serde_json::from_str(include_str!(
        "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    ))
    .unwrap();
    for provider in catalog["providers"].as_array_mut().unwrap() {
        if provider["classification"] == "local" {
            provider["endpoint"]["base_url"] = Value::String("http://127.0.0.1:1".into());
            provider["endpoint"]["base_url_env"] = Value::String("LOCAL_LLM_BASE_URL".into());
        }
    }
    let catalog_path = project.path().join("catalog.json");
    std::fs::write(&catalog_path, catalog.to_string()).unwrap();
    env.set("BURIN_HOME", home.path());
    env.set("BURIN_PROVIDER_CATALOG", &catalog_path);
    env.set("OPENAI_API_KEY", "sk-test-readiness-not-a-real-key");
    for name in [
        "OLLAMA_HOST",
        "LOCAL_LLM_BASE_URL",
        "LLAMACPP_BASE_URL",
        "VLLM_BASE_URL",
        "MLX_BASE_URL",
    ] {
        env.set(name, "http://127.0.0.1:1");
    }

    let (selected, startup) =
        first_run::configure(project.path().to_str().unwrap(), None, true).unwrap();
    let first_run::LocalStartup::Suggest { route } = startup else {
        panic!("an unavailable local route must offer a keyed provider");
    };
    let provider_catalog = burin_tui_util::model_catalog::ProviderCatalog::try_load_for_project(
        project.path().to_str().unwrap(),
    )
    .unwrap();
    let expected = provider_catalog
        .default_model_for_provider("openai")
        .unwrap();
    assert_eq!(route.provider, "openai");
    assert_eq!(route.model_id, expected.model_id);
    assert_ne!(
        selected.provider, route.provider,
        "the offer must not select it"
    );

    // The same key in the folder's own `.env` waits for trust: the folder
    // opens, and trusting it brings the key, its questions and the offer.
    env.remove("OPENAI_API_KEY");
    std::fs::write(
        project.path().join(".env"),
        "OPENAI_API_KEY=sk-test-readiness-not-a-real-key\n",
    )
    .unwrap();
    let root = project.path().to_str().unwrap();
    assert!(matches!(
        first_run::configure(root, None, false).unwrap().1,
        first_run::LocalStartup::AwaitsFolderKeys
    ));
    let mut app = burin_tui_app::core::App::new_with_project_root(root.to_owned());
    app.first_run_asks_destination = true;
    app.awaits_folder_keys = true;
    app.workspace_trust_prompted = true;
    app.adopt_trusted_folder_keys();
    assert!(app.model_suggestion.is_none() && !app.first_run_hosted_credential);
    burin_tui_util::workspace_trust::declare_trusted_for_run(root);
    app.adopt_trusted_folder_keys();
    assert_eq!(
        app.model_suggestion.map(|route| route.provider).as_deref(),
        Some("openai")
    );
    assert!(app.first_run_hosted_credential, "asks where prompts may go");
    assert!(
        !app.workspace_trust_prompted,
        "so that question can still be put"
    );
}

#[test]
fn keyless_example_edits_and_reads_back_without_touching_the_original_project() {
    let project = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    let env = hermetic_guard(
        &[
            "BURIN_HOME",
            "BURIN_PROVIDER_CATALOG",
            "BURIN_LLM_MOCK_PATH",
            "HARN_LLM_PROVIDER",
            "HARN_LLM_MODEL",
            "OLLAMA_HOST",
            "LOCAL_LLM_BASE_URL",
            "LLAMACPP_BASE_URL",
            "VLLM_BASE_URL",
            "MLX_BASE_URL",
        ],
        &home.path().join("config"),
    );
    std::fs::write(project.path().join("README.md"), "My existing project\n").unwrap();
    let mut catalog: Value = serde_json::from_str(include_str!(
        "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    ))
    .unwrap();
    // The offline example must work even when no hosted route is eligible for
    // automatic selection, as well as when no local model is installed.
    for variant in catalog["variants"].as_array_mut().unwrap() {
        variant["automatic_eligibility"] = Value::Null;
    }
    for provider in catalog["providers"].as_array_mut().unwrap() {
        if provider["classification"] == "local" {
            provider["endpoint"]["base_url"] = Value::String("http://127.0.0.1:1".into());
            provider["endpoint"]["base_url_env"] = Value::String("LOCAL_LLM_BASE_URL".into());
        }
    }
    let catalog_path = project.path().join("catalog.json");
    std::fs::write(&catalog_path, catalog.to_string()).unwrap();
    env.set("BURIN_HOME", home.path());
    env.set("BURIN_PROVIDER_CATALOG", &catalog_path);
    for name in [
        "OLLAMA_HOST",
        "LOCAL_LLM_BASE_URL",
        "LLAMACPP_BASE_URL",
        "VLLM_BASE_URL",
        "MLX_BASE_URL",
    ] {
        env.set(name, "http://127.0.0.1:1");
    }
    let (_, first_run::LocalStartup::Demo(demo)) =
        first_run::configure(project.path().to_str().unwrap(), None, false).unwrap()
    else {
        panic!("unreachable runtimes must offer an offline example");
    };
    assert!(demo.root.starts_with(home.path()));
    assert!(!burin_tui_permissions::workspace_is_untrusted_read_only(
        demo.root.to_str().unwrap()
    ));
    assert!(
        burin_tui_permissions::workspace_is_untrusted_read_only(project.path().to_str().unwrap()),
        "creating a sample must not authorize the original project"
    );
    assert!(!demo.allows_prompt("Change my real project", 1));
    assert!(!demo.allows_prompt(DEMO_PROMPT, 2));
    assert!(demo.allows_prompt(DEMO_PROMPT, 1));
    let (_, first_run::LocalStartup::Demo(environment_demo)) =
        first_run::configure(project.path().to_str().unwrap(), None, false).unwrap()
    else {
        panic!("unreachable runtimes must offer an offline example");
    };
    let (environment_output, environment_code) = common::run_headless_with_env(
        &environment_demo.root,
        &[
            "--print-json",
            "agent",
            "--approve",
            "auto",
            "--no-web",
            "--timeout",
            common::AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--task",
            DEMO_PROMPT.trim(),
        ],
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog_path.to_string_lossy().into_owned(),
            ),
            (
                "BURIN_LLM_MOCK_PATH",
                environment_demo
                    .replay_path()
                    .to_string_lossy()
                    .into_owned(),
            ),
        ],
    );
    assert_eq!(environment_code, 0, "{environment_output}");
    assert_eq!(
        std::fs::read_to_string(environment_demo.root.join("README.md")).unwrap(),
        "# My first Burin project\n\nA sample file for Burin's recorded offline example.\n"
    );
    // A recording that can continue against a real provider must not inherit
    // the pure replay's exemption from automatic model readiness.
    let credential_file = demo.root.join(".env");
    let credential_contents = "OPENAI_API_KEY=synthetic-replay-provider-key\n";
    std::fs::write(&credential_file, credential_contents).unwrap();
    let live_tail = demo.root.join("live-tail.jsonl");
    std::fs::write(
        &live_tail,
        "{\"schemaVersion\":1,\"strictScopes\":false,\"liveAfterCalls\":1}\n\
         {\"id\":\"first\",\"scope\":\"agent.main\",\"consume\":\"once\",\"match\":\"*\",\"text\":\"Done.\"}\n",
    )
    .unwrap();
    let (live_output, live_code) = common::run_headless_with_env(
        &demo.root,
        &[
            "--print-json",
            "agent",
            "--llm-mock",
            live_tail.to_str().unwrap(),
            "--task",
            DEMO_PROMPT.trim(),
        ],
        None,
        &[(
            "BURIN_PROVIDER_CATALOG",
            catalog_path.to_string_lossy().into_owned(),
        )],
    );
    assert_ne!(live_code, 0, "{live_output}");
    assert!(
        live_output.contains("No automatic model is ready"),
        "{live_output}"
    );
    let (environment_live_output, environment_live_code) = common::run_headless_with_env(
        &demo.root,
        &["--print-json", "agent", "--task", DEMO_PROMPT.trim()],
        None,
        &[
            (
                "BURIN_PROVIDER_CATALOG",
                catalog_path.to_string_lossy().into_owned(),
            ),
            (
                "BURIN_LLM_MOCK_PATH",
                live_tail.to_string_lossy().into_owned(),
            ),
        ],
    );
    assert_ne!(environment_live_code, 0, "{environment_live_output}");
    assert!(
        environment_live_output.contains("No automatic model is ready"),
        "{environment_live_output}"
    );
    assert_eq!(
        std::fs::read_to_string(&credential_file).unwrap(),
        credential_contents
    );
    let replay = demo.root.join("demo.jsonl");
    let run_example = |example: &first_run::OfflineDemo| {
        let replay = example.replay_path();
        common::run_headless_with_env(
            &example.root,
            &[
                "--print-json",
                "agent",
                "--approve",
                "auto",
                "--no-web",
                "--llm-mock",
                replay.to_str().unwrap(),
                "--timeout",
                common::AGENT_TEST_TIMEOUT_SECONDS,
                "--inactivity-timeout",
                common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
                "--task",
                DEMO_PROMPT.trim(),
            ],
            None,
            &[(
                "BURIN_PROVIDER_CATALOG",
                catalog_path.to_string_lossy().into_owned(),
            )],
        )
    };
    let (stdout, code) = run_example(&demo);
    common::assert_workspace_was_trusted(&stdout, &demo.root);
    let result: Value = serde_json::from_str(&stdout).expect("real turn envelope");
    assert_eq!(code, 0, "{stdout}");
    assert_eq!(result["completed"], true, "{stdout}");
    let events = result["tool_call_events"]
        .as_array()
        .expect("measured tool lifecycle");
    let starts: Vec<_> = events
        .iter()
        .filter(|event| event["event"] == "tool_call")
        .map(|event| event["tool_name"].as_str().unwrap())
        .collect();
    assert_eq!(
        starts,
        ["look", "edit", "look", "run"],
        "read, edit, read-back and the real sample verifier must fire"
    );
    assert_eq!(
        result["completion_receipt"]["product_session"]["declared_verify_command"], "",
        "{stdout}"
    );
    assert_eq!(
        result["completion_receipt"]["product_session"]["any_verification_ran"], true,
        "{stdout}"
    );
    let verification = events
        .iter()
        .find(|event| event["tool_name"] == "run" && event["event"] == "tool_call")
        .expect("the verifier must actually be dispatched");
    let verifier_argv = verification["raw_input"]["argv"]
        .as_array()
        .expect("structured verifier argv");
    assert_eq!(verifier_argv.len(), 3);
    assert_eq!(verifier_argv[1], "test");
    assert_eq!(verifier_argv[2], "verify-README.harn");
    let expected_replay: Vec<Value> = std::fs::read_to_string(&replay)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    let supplied = expected_replay
        .iter()
        .find(|row| row["id"] == "verify")
        .unwrap();
    assert_eq!(
        verification["raw_input"]["argv"],
        supplied["tool_calls"][0]["arguments"]["argv"]
    );
    let verifier_result = events
        .iter()
        .find(|event| {
            event["tool_name"] == "run"
                && event["event"] == "tool_call_update"
                && event["raw_output"]["data"]["run_outcome"]["exit_code"].is_number()
        })
        .expect("the verifier must return a terminal result");
    assert_eq!(
        verifier_result["raw_output"]["data"]["run_outcome"]["command_status"], "succeeded",
        "{verifier_result}"
    );
    assert_eq!(
        verifier_result["raw_output"]["data"]["run_outcome"]["exit_code"], 0,
        "{verifier_result}"
    );
    let read_back = events
        .iter()
        .rev()
        .find(|event| event["tool_name"] == "look" && event["event"] == "tool_call_update")
        .expect("read-back result must be measured");
    assert!(
        read_back["raw_output"]
            .to_string()
            .contains("My first Burin project"),
        "{read_back}"
    );
    assert_eq!(
        std::fs::read_to_string(demo.root.join("README.md")).unwrap(),
        "# My first Burin project\n\nA sample file for Burin's recorded offline example.\n"
    );
    assert_eq!(
        std::fs::read_to_string(project.path().join("README.md")).unwrap(),
        "My existing project\n"
    );
    // A recorded final answer can stop the turn, but cannot turn a failed
    // title assertion into verified work: the file changed and its check fails,
    // so the run exits 1. Use the same undeclared TUI input.
    let (_, first_run::LocalStartup::Demo(failing_demo)) =
        first_run::configure(project.path().to_str().unwrap(), None, false).unwrap()
    else {
        panic!("unreachable runtimes must offer an offline example");
    };
    let failing_replay = failing_demo.replay_path();
    let mut rows: Vec<Value> = std::fs::read_to_string(&failing_replay)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    rows.iter_mut().find(|row| row["id"] == "edit").unwrap()["tool_calls"][0]["arguments"]
        ["new_string"] = Value::String("# Incorrect title".into());
    std::fs::write(
        &failing_replay,
        rows.iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n")
            + "\n",
    )
    .unwrap();
    let (failed_stdout, failed_code) = run_example(&failing_demo);
    let failed: Value = serde_json::from_str(&failed_stdout).unwrap();
    assert_eq!(failed_code, 1, "{failed_stdout}");
    assert_eq!(failed["completed"], false, "{failed_stdout}");
    assert_eq!(failed["completion"], "incomplete", "{failed_stdout}");
    assert_eq!(
        failed["completion_receipt"]["stop_decision"]["accepted"], true,
        "{failed_stdout}"
    );
    assert_eq!(
        failed["completion_receipt"]["gate_passed"], false,
        "{failed_stdout}"
    );
    assert_eq!(
        failed["completion_receipt"]["product_session"]["declared_verifier_passed"], false,
        "{failed_stdout}"
    );
    assert_eq!(
        failed["completion_receipt"]["product_session"]["gate_reason"], "failed_verification",
        "{failed_stdout}"
    );
    assert!(
        failed["tool_call_events"]
            .as_array()
            .unwrap()
            .iter()
            .any(|event| event["tool_name"] == "run" && event["event"] == "tool_call_update"),
        "the failing verifier must actually reach a result: {failed_stdout}"
    );
    let (transport, mut requests) = burin_tui_engine::ChannelTransport::for_test();
    let mut app = burin_tui_app::core::App::new_with_project_root(demo.root.to_string_lossy());
    app.session_id = Some("offline-demo".into());
    app.offline_demo = Some(demo);
    assert_eq!(app.view().model_label.name, "Offline demo");
    app.submit_text(&transport, "Change my real project")
        .unwrap();
    assert!(
        requests.try_recv().is_err(),
        "arbitrary work must not enter replay"
    );
    app.submit_text(&transport, DEMO_PROMPT).unwrap();
    assert_eq!(
        requests.try_recv().expect("sample prompt must be sent")["method"],
        "session/prompt"
    );
    app.submit_text(&transport, DEMO_PROMPT).unwrap();
    assert!(
        requests.try_recv().is_err(),
        "replay must not answer a later prompt or steer"
    );
}
