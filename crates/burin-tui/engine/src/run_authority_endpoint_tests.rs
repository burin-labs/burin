//! Captured provider endpoints at prepared-run admission.

use super::*;

#[test]
fn prepared_provider_endpoint_uses_each_project_snapshot_without_exporting_it() {
    let _env_lock = crate::test_support::SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let provider_name = harn_vm::llm_config::provider_names()
        .into_iter()
        .find(|name| provider_config(name).is_some_and(|provider| provider.base_url_env.is_some()))
        .expect("catalog provider with an endpoint input");
    let provider = provider_config(&provider_name).expect("catalog provider");
    let endpoint_key = provider.base_url_env.as_deref().expect("endpoint input");
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        endpoint_key,
        "BURIN_HOME",
        "BURIN_EVAL_ENV_FILE",
        "BURIN_EVAL_DOTENV_PATH",
        "HARN_PROJECT_ROOT",
    ]);
    let home = tempfile::tempdir().expect("private machine config");
    guard.set("BURIN_HOME", home.path());
    let engine = EngineConfig::default().non_interactive();
    let prepare = |project: &Path| {
        let contract = prepare_fixture(HeadlessPreparedRunConfig {
            intent_id: "captured-endpoint".to_string(),
            project_root: project,
            provider: &provider_name,
            additional_providers: Vec::new(),
            receipt_path: project.join("authority.ndjson"),
            engine: &engine,
            time_budget: Duration::from_secs(30),
            spend_ceiling: engine.budget,
            time_ceiling: Duration::from_secs(30),
            provider_io: true,
            approval_available: true,
            link_requirement: crate::link_probe::LinkRequirement::NotRequired {
                reason: crate::link_probe::LinkNotRequiredReason::NoVerifier,
            },
            cancellation: None,
        })?;
        assert!(harn_vm::security::session_environment::current_session_environment().is_none());
        assert!(std::env::var_os(endpoint_key).is_none());
        assert_eq!(contract.network.len(), 1);
        let AuthorityRequirement::Network(requirement) = &contract.network[0] else {
            panic!("provider endpoint must declare network authority");
        };
        Ok::<String, anyhow::Error>(requirement.destination.clone())
    };
    let default_project = tempfile::tempdir().expect("default project");
    let parent = harn_vm::security::SessionEnvironment::launch(
        harn_vm::security::EnvironmentPolicyKind::Isolated,
        Vec::new(),
        &|_| None,
    )
    .expect("enclosing isolated policy");
    {
        let _scope = harn_vm::security::session_environment::declare_session_environment_if_absent(
            parent.clone(),
        );
        let refused = prepare(default_project.path());
        assert!(refused
            .expect_err("enclosing session must refuse")
            .to_string()
            .contains("outside an active session"));
        assert_eq!(
            harn_vm::security::session_environment::current_session_environment(),
            Some(parent)
        );
        assert!(!default_project.path().join("authority.ndjson").exists());
    }
    assert_eq!(
        prepare(default_project.path()).expect("default prepared endpoint"),
        network_requirement(&provider_name, &provider.base_url)
            .expect("default endpoint")
            .destination,
    );
    for (name, endpoint) in [
        ("project-a", "https://endpoint-a.invalid/v1"),
        ("project-b", "https://endpoint-b.invalid/v1"),
    ] {
        let project = tempfile::tempdir().expect(name);
        burin_tui_util::workspace_trust::declare_trusted_for_run(&project.path().to_string_lossy());
        std::fs::write(
            project.path().join(".env"),
            format!("{endpoint_key}={endpoint}\n"),
        )
        .expect("project endpoint declaration");
        assert_eq!(
            prepare(project.path()).expect("project prepared endpoint"),
            network_requirement(&provider_name, endpoint)
                .expect("project endpoint")
                .destination
        );
    }
}
