//! Tests for [`super`]: the run authority contract, its spend ceilings,
//! and the session environment a run declares.
//!
//! Split out of `run_authority.rs` to keep that file under the source
//! length cap. Nothing here changed in the move.

#[path = "run_authority_endpoint_tests.rs"]
mod endpoint_snapshot;

use std::sync::atomic::{AtomicUsize, Ordering};

use burin_tui_util::agent_config::{SpendCeilingSource, SpendDimensions, SpendOptOutOwner};

use harn_vm::prepared_run::{MemoryAuthorityReceiptSink, RUN_AUTHORITY_RECEIPT_SCHEMA};

use super::*;

/// Preparation reads saved privacy settings and process environment. Every
/// fixture uses the same lock as the writers, including guards in other crates.
fn prepare_fixture(
    config: HeadlessPreparedRunConfig<'_>,
) -> anyhow::Result<PreparedHeadlessCodingRun> {
    with_preparation_environment(|| super::prepared_headless_coding_run(config))
}

fn with_preparation_environment<T>(prepare: impl FnOnce() -> T) -> T {
    let _environment = burin_tui_util::test_env::EnvGuard::new(&[]);
    prepare()
}

#[test]
fn preparation_holds_the_same_environment_lock_as_profile_writers() {
    with_preparation_environment(|| {
        // The shared owner refuses a second exclusive take on this thread.
        // An unlocked preparation closure accepts it, so that old path fails
        // this control without relying on scheduler delays or missing output.
        let conflict = std::panic::catch_unwind(burin_tui_util::test_env::lock);
        assert!(conflict.is_err(), "preparation must hold the writer lock");
        // The owner's supported nested guard must still work. It restores
        // fields without releasing the preparation's outer read admission.
        let writer = burin_tui_util::test_env::EnvGuard::new(&["BURIN_HOME"]);
        let home = tempfile::tempdir().expect("private profile");
        writer.set("BURIN_HOME", home.path());
        std::fs::write(home.path().join("config.json"), "{broken").unwrap();
        assert!(burin_tui_util::privacy_profile::load().is_err());
        std::fs::write(home.path().join("config.json"), "{}").unwrap();
        assert!(burin_tui_util::privacy_profile::load().unwrap().is_none());
    });
}

#[test]
fn machine_privacy_literal_reaches_runtime_and_cannot_be_replaced_by_project_env() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_HOME",
        burin_tui_util::privacy_profile::HOST_BOUNDARY_ENV,
    ]);
    let home = tempfile::tempdir().expect("private machine config");
    guard.set("BURIN_HOME", home.path());
    let key = burin_tui_util::privacy_profile::HOST_BOUNDARY_ENV;
    guard.set(
        key,
        r#"{"reach":"any_hosted","allow_training_discounts":true}"#,
    );
    let config = home.path().join("config.json");
    // Both embedded-server admission and session authority enforce the same
    // local-only floor before a choice. Project environment cannot widen it.
    for (stored, expected) in [
        (
            r#"{}"#,
            r#"{"reach":"local_only","allow_training_discounts":false}"#,
        ),
        (
            r#"{"privacy":{"inferenceReach":"localOnly","allowTrainingDiscounts":false}}"#,
            r#"{"reach":"local_only","allow_training_discounts":false}"#,
        ),
        (
            r#"{"privacy":{"inferenceReach":"hostedOpenWeight","allowTrainingDiscounts":false}}"#,
            r#"{"reach":"hosted_open_weight","allow_training_discounts":false}"#,
        ),
    ] {
        std::fs::write(&config, stored).unwrap();
        assert_eq!(
            serde_json::to_value(crate::inference_privacy::host_boundary().unwrap()).unwrap(),
            serde_json::from_str::<serde_json::Value>(expected).unwrap()
        );
        let declared = declared_session_environment(&[key.to_string()], &[]).unwrap();
        // The boundary, and the children's secret chain every run states.
        assert_eq!(declared.policy.grants.len(), 2);
        assert_eq!(declared.granted_in_process, vec![key]);
        let resolved = harn_vm::security::SessionEnvironment::launch(
            declared.policy.kind,
            declared.policy.grants,
            &|_| Some("untrusted-project-value".to_string()),
        )
        .expect("literal policy launches through Harn owner");
        assert_eq!(
            resolved
                .env_exposure_for(key, &|_, _| None)
                .unwrap()
                .as_deref(),
            Some(expected)
        );
        let child = harn_vm::security::resolve_env(&resolved, &|_| None, &|_, _| None).unwrap();
        assert!(
            !child.contains_key(key),
            "model ceiling is in-process authority"
        );
    }
    std::fs::write(&config, r#"{"privacy":{"inferenceReach":"anyHosted"}}"#).unwrap();
    assert!(
        declared_session_environment(&[], &[]).is_err(),
        "a supplied incomplete profile must stop preparation"
    );
}

/// bc#10392. A run whose own chain is the file store hands its children the
/// `env` chain and never the store's location.
///
/// Tested here rather than through the shipped binary because a replay run
/// never selects the file store: a pure mock disables credential projection
/// and writes `env` itself, so a headless fixture would pass with the defect
/// in place. The resolver is Harn's own, the one the spawn seam uses.
#[test]
fn children_hold_the_env_secret_chain_whatever_the_run_resolves_through() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_HOME",
        "HARN_SECRET_PROVIDERS",
        "HARN_SECRET_FILE_PATH",
    ]);
    let home = tempfile::tempdir().expect("private machine config");
    guard.set("BURIN_HOME", home.path());
    guard.set("HARN_SECRET_PROVIDERS", "file");
    guard.set("HARN_SECRET_FILE_PATH", "/private/burin/harn-secrets.json");
    let admitted = HOST_RUNTIME_ENVIRONMENT
        .iter()
        .map(|row| row.name.to_string())
        .chain(["HARN_SECRET_PROVIDERS".to_string()])
        .collect::<Vec<_>>();
    let declared = declared_session_environment(&admitted, &[]).unwrap();
    let launcher = |name: &str| std::env::var(name).ok();
    let session = harn_vm::security::SessionEnvironment::launch(
        declared.policy.kind,
        declared.policy.grants,
        &launcher,
    )
    .expect("the declared policy launches");
    let child = harn_vm::security::resolve_env(&session, &launcher, &|_, _| None).unwrap();
    assert_eq!(
        child.get("HARN_SECRET_PROVIDERS").map(String::as_str),
        Some("env"),
        "a child must resolve from its own environment, not the run's store"
    );
    assert!(
        !child.contains_key("HARN_SECRET_FILE_PATH"),
        "the store's location must not reach a model-run command"
    );
    assert_eq!(
        std::env::var("HARN_SECRET_PROVIDERS").as_deref(),
        Ok("file"),
        "the run's own chain is left as it was"
    );
}

struct FixtureExecutor {
    requirements: Vec<AuthorityRequirement>,
    model_calls: Arc<AtomicUsize>,
}

/// The host runtime table is a security boundary, so the rule that keeps
/// it one is enforced here rather than asked for in a comment: every name
/// on it says what breaks without it, and appears once.
///
/// This is also what makes `reason` a field rather than a doc comment.
/// A reason nothing reads is a reason nobody has to write, and the next
/// row added under deadline would be a bare name with no account of why
/// the agent's tool subprocesses may read it.
#[test]
fn every_declared_host_runtime_variable_states_what_breaks_without_it() {
    let mut seen = BTreeSet::new();
    for row in HOST_RUNTIME_ENVIRONMENT {
        assert!(
            !row.reason.trim().is_empty(),
            "{} is declared with no account of what breaks without it",
            row.name,
        );
        assert!(
            seen.insert(row.name),
            "{} is declared twice in the host runtime table",
            row.name,
        );
        assert!(
            !row.name.is_empty() && !row.name.contains('*'),
            "{} is not an exact variable name; the table admits names, \
             never patterns or prefixes",
            row.name,
        );
    }
}

#[test]
fn corepack_install_root_reaches_the_granted_session() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&["COREPACK_HOME"]);
    guard.set("COREPACK_HOME", "/tmp/burin-corepack-probe");
    let declared = declared_session_environment(&host_runtime_environment_names(), &[])
        .expect("resolve granted session environment");

    assert_eq!(declared.policy.kind.as_str(), "granted");
    assert!(declared.granted.contains(&"COREPACK_HOME".to_string()));
    assert!(declared.admitted.contains(&"COREPACK_HOME".to_string()));
    assert!(!declared.dropped.contains(&"COREPACK_HOME".to_string()));
}

#[test]
fn selected_git_author_reaches_repository_checks() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&["GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL"]);
    guard.set("GIT_AUTHOR_NAME", "Burin repair fixture");
    guard.set("GIT_AUTHOR_EMAIL", "repair@example.invalid");
    let declared = declared_session_environment(&host_runtime_environment_names(), &[])
        .expect("resolve granted session environment");
    assert_eq!(
        declared
            .child_environment
            .get("GIT_AUTHOR_NAME")
            .map(String::as_str),
        Some("Burin repair fixture")
    );
    assert_eq!(
        declared
            .child_environment
            .get("GIT_AUTHOR_EMAIL")
            .map(String::as_str),
        Some("repair@example.invalid")
    );
}

#[test]
fn explicit_cache_bypass_reaches_the_declared_session_without_a_replay_fixture() {
    let guard =
        burin_tui_util::test_env::EnvGuard::new(&["BURIN_CACHE_DISABLE", "BURIN_LLM_MOCK_PATH"]);
    guard.set("BURIN_CACHE_DISABLE", "1");
    guard.remove("BURIN_LLM_MOCK_PATH");
    let declared = declared_session_environment(&host_runtime_environment_names(), &[])
        .expect("resolve the product's declared session environment");

    assert_eq!(declared.policy.kind.as_str(), "granted");
    assert!(declared
        .granted
        .contains(&"BURIN_CACHE_DISABLE".to_string()));
    assert!(declared
        .admitted
        .contains(&"BURIN_CACHE_DISABLE".to_string()));
    assert!(!declared
        .dropped
        .contains(&"BURIN_CACHE_DISABLE".to_string()));
    assert!(!declared
        .granted
        .contains(&"BURIN_LLM_MOCK_PATH".to_string()));
}

#[test]
fn replay_fixture_is_an_exact_prepared_filesystem_read_requirement() {
    // The wrapper preflight asks cargo, and cargo reads the ambient
    // wrapper variables, so preparing a run is now an environment READ.
    // Without this lock a sibling case that sets RUSTC_WRAPPER to a
    // missing path mid-flight makes this one block for its fixture.
    let _env_lock = crate::test_support::SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let project = tempfile::tempdir().expect("project");
    let fixtures = tempfile::tempdir().expect("fixtures");
    let fixture = fixtures.path().join("mock.jsonl");
    let sibling = fixtures.path().join("sibling.jsonl");
    std::fs::write(&fixture, "{}\n").expect("fixture");
    std::fs::write(&sibling, "{}\n").expect("sibling");
    let fixture = std::fs::canonicalize(&fixture).expect("canonical fixture");
    let sibling = std::fs::canonicalize(&sibling).expect("canonical sibling");
    let mut engine = EngineConfig::default().non_interactive();
    engine.llm_mock = crate::llm_mock::Mode::Replay(fixture.clone());

    let contract = prepare_fixture(HeadlessPreparedRunConfig {
        intent_id: "exact-replay-authority".to_string(),
        project_root: project.path(),
        provider: "openai",
        additional_providers: Vec::new(),
        receipt_path: project.path().join("authority.ndjson"),
        engine: &engine,
        time_budget: Duration::from_secs(30),
        spend_ceiling: engine.budget,
        time_ceiling: Duration::from_secs(30),
        provider_io: false,
        approval_available: true,
        link_requirement: crate::link_probe::LinkRequirement::NotRequired {
            reason: crate::link_probe::LinkNotRequiredReason::NoVerifier,
        },
        cancellation: None,
    })
    .expect("prepared contract");
    let roots = contract
        .filesystem_read
        .iter()
        .filter_map(|requirement| match requirement {
            AuthorityRequirement::FilesystemRead { root } => Some(root.as_str()),
            _ => None,
        })
        .collect::<Vec<_>>();
    let fixture = fixture.to_string_lossy();
    let sibling = sibling.to_string_lossy();
    let parent = fixtures.path().to_string_lossy();

    assert!(roots.contains(&fixture.as_ref()));
    assert!(!roots.contains(&sibling.as_ref()));
    assert!(!roots.contains(&parent.as_ref()));
    assert!(!contract
        .intent
        .capability_policy
        .process_sandbox
        .read_roots
        .contains(&fixture.into_owned()));
}

#[async_trait::async_trait]
impl PreparedRunExecutor for FixtureExecutor {
    type Output = ();
    type Error = String;

    async fn execute(&self, authority: &AuthorityUse) -> std::result::Result<(), String> {
        for requirement in &self.requirements {
            authority.authorize(requirement)?;
        }
        self.model_calls.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

#[tokio::test]
async fn production_shaped_headless_contract_batches_once_and_records_use() {
    // The wrapper preflight asks cargo, and cargo reads the ambient wrapper
    // variables, so preparing a run is now an environment READ. Without this
    // lock a sibling case that sets RUSTC_WRAPPER to a missing path mid-flight
    // makes this one block for its fixture.
    let env_lock = crate::test_support::SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let project = tempfile::tempdir().expect("project");
    let receipt_path = project.path().join("authority.ndjson");
    let mut engine = EngineConfig::default().non_interactive();
    // A production headless run always carries a resolved spend ceiling now,
    // and Harn refuses to prepare a run whose budget is incomplete. Giving
    // the fixture one keeps this a contract test rather than a budget test;
    // `an_unresolved_spend_ceiling_blocks_preparation` covers the other arm.
    engine.budget = BudgetConfig {
        max_cost_usd: Some(5.0),
        max_tokens: None,
        source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
    };
    let mut contract = prepare_fixture(HeadlessPreparedRunConfig {
        intent_id: "burin-steel-thread".to_string(),
        project_root: project.path(),
        provider: "openai",
        additional_providers: Vec::new(),
        receipt_path: receipt_path.clone(),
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
    })
    .expect("prepared contract");
    let mut requirements = vec![contract.filesystem_write.clone()];
    requirements.extend(contract.filesystem_read.clone());
    // Released here, not at the end: the environment read happened while the
    // contract was built, and holding a std guard across the await below is
    // both unnecessary and a clippy error.
    drop(env_lock);
    requirements.extend(contract.process.clone());
    requirements.extend(contract.environment.clone());
    requirements.extend(contract.secrets.clone());
    requirements.extend(contract.network.clone());
    let model_calls = Arc::new(AtomicUsize::new(0));
    let prepared = PreparedRun::new(
        FixtureExecutor {
            requirements,
            model_calls: model_calls.clone(),
        },
        Arc::new(NdjsonAuthorityReceiptSink::new(&receipt_path)),
    );

    let batch = match prepared.prepare(contract.intent.clone(), contract.host_facts.clone()) {
        PreparationOutcome::NeedsApproval {
            batched_requests, ..
        } => batched_requests,
        _ => panic!("expected one review batch"),
    };
    assert!(!batch.groups.is_empty());
    assert_eq!(model_calls.load(Ordering::SeqCst), 0);
    contract
        .host_facts
        .approved_batches
        .insert(batch.batch_fingerprint, ToolPermissionDecider::UserPolicy);
    let lease = match prepared.prepare(contract.intent, contract.host_facts) {
        PreparationOutcome::Ready {
            authority_lease, ..
        } => authority_lease,
        _ => panic!("expected approved lease"),
    };
    let terminal = match prepared.execute(lease).await {
        ExecutionOutcome::Completed { receipt, .. } => receipt,
        ExecutionOutcome::ExecutorFailed { error, .. }
        | ExecutionOutcome::AuthorityFailed { error, .. } => {
            panic!("execution failed: {error}")
        }
    };
    assert_eq!(model_calls.load(Ordering::SeqCst), 1);
    assert!(!terminal.used.is_empty());
    assert!(!terminal.unused.is_empty());
    assert!(terminal.denied.is_empty());
    assert!(!terminal.policy_decisions.is_empty());
    assert!(terminal.policy_decisions.iter().all(|decision| {
        decision.policy_decision["type"] == "harn.permission_policy_decision.v1"
    }));
    assert!(terminal
        .deciders
        .values()
        .any(|decider| *decider == ToolPermissionDecider::UserPolicy));
    let ndjson = std::fs::read_to_string(&receipt_path).expect("authority NDJSON");
    let events = ndjson
        .lines()
        .map(|line| serde_json::from_str::<serde_json::Value>(line).expect("receipt row"))
        .collect::<Vec<_>>();
    assert_eq!(events.len(), 5);
    assert_eq!(events[0]["stage"], "startup");
    assert_eq!(events[1]["stage"], "needs_approval");
    assert_eq!(events[2]["stage"], "startup");
    assert_eq!(events[3]["stage"], "ready");
    assert_eq!(events[4]["stage"], "terminal");
    assert_eq!(events[4]["status"], "completed");
}

#[test]
fn unavailable_headless_approval_is_denied_before_executor_or_model() {
    // The wrapper preflight asks cargo, and cargo reads the ambient
    // wrapper variables, so preparing a run is now an environment READ.
    // Without this lock a sibling case that sets RUSTC_WRAPPER to a
    // missing path mid-flight makes this one block for its fixture.
    let _env_lock = crate::test_support::SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let project = tempfile::tempdir().expect("project");
    let engine = EngineConfig::default().non_interactive();
    let contract = prepare_fixture(HeadlessPreparedRunConfig {
        intent_id: "burin-denied-thread".to_string(),
        project_root: project.path(),
        provider: "openai",
        additional_providers: Vec::new(),
        receipt_path: project.path().join("authority.ndjson"),
        engine: &engine,
        time_budget: Duration::from_secs(30),
        spend_ceiling: engine.budget,
        time_ceiling: Duration::from_secs(30),
        provider_io: true,
        approval_available: false,
        cancellation: None,
        link_requirement: crate::link_probe::LinkRequirement::NotRequired {
            reason: crate::link_probe::LinkNotRequiredReason::NoVerifier,
        },
    })
    .expect("prepared contract");
    assert_eq!(
        contract.host_facts.approval_policy.posture(),
        RunAuthorityPosture {
            interactivity: RunInteractivity::NonInteractive,
            approval_availability: ApprovalAvailability::Unavailable,
            workspace_trust: WorkspaceTrust::HostMaterialized,
        }
    );
    let model_calls = Arc::new(AtomicUsize::new(0));
    let prepared = PreparedRun::new(
        FixtureExecutor {
            requirements: Vec::new(),
            model_calls: model_calls.clone(),
        },
        Arc::new(MemoryAuthorityReceiptSink::default()),
    );
    match prepared.prepare(contract.intent, contract.host_facts) {
        PreparationOutcome::Blocked { diagnostics, .. } => assert!(diagnostics
            .iter()
            .any(|diagnostic| diagnostic.code == "policy_denied"
                && diagnostic.message.starts_with("approval unavailable:"))),
        _ => panic!("unavailable headless approval must block"),
    }
    assert_eq!(model_calls.load(Ordering::SeqCst), 0);
}

#[test]
fn provider_free_run_requests_no_network_or_secret_authority() {
    // The wrapper preflight asks cargo, and cargo reads the ambient
    // wrapper variables, so preparing a run is now an environment READ.
    // Without this lock a sibling case that sets RUSTC_WRAPPER to a
    // missing path mid-flight makes this one block for its fixture.
    let _env_lock = crate::test_support::SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let project = tempfile::tempdir().expect("project");
    let engine = EngineConfig::default()
        .non_interactive()
        .without_provider_credentials();
    let contract = prepare_fixture(HeadlessPreparedRunConfig {
        intent_id: "burin-provider-free".to_string(),
        project_root: project.path(),
        provider: "openai",
        additional_providers: Vec::new(),
        receipt_path: project.path().join("authority.ndjson"),
        engine: &engine,
        time_budget: Duration::from_secs(30),
        spend_ceiling: engine.budget,
        time_ceiling: Duration::from_secs(30),
        provider_io: false,
        approval_available: true,
        link_requirement: crate::link_probe::LinkRequirement::NotRequired {
            reason: crate::link_probe::LinkNotRequiredReason::NoVerifier,
        },
        cancellation: None,
    })
    .expect("provider-free contract");
    assert!(contract.network.is_empty());
    assert!(contract.secrets.is_empty());
    assert!(contract.intent.network.is_empty());
    assert!(contract.intent.secrets.is_empty());
}

#[test]
fn prepared_run_declares_independent_reviewer_route_before_execution() {
    let _env_lock = crate::test_support::SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let project = tempfile::tempdir().expect("project");
    let engine = EngineConfig::default().non_interactive();
    let contract = prepare_fixture(HeadlessPreparedRunConfig {
        intent_id: "independent-reviewer".to_string(),
        project_root: project.path(),
        provider: "anthropic",
        additional_providers: vec!["openai".to_string()],
        receipt_path: project.path().join("authority.ndjson"),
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
    })
    .expect("prepared contract");

    let secret_consumers: BTreeSet<_> = contract
        .intent
        .secrets
        .iter()
        .map(|secret| {
            (
                secret.consumer.id.as_str(),
                secret.consumer.environment_name.as_deref(),
            )
        })
        .collect();
    assert!(secret_consumers.contains(&("anthropic", Some("ANTHROPIC_API_KEY"))));
    assert!(secret_consumers.contains(&("openai", Some("OPENAI_API_KEY"))));
    assert!(contract
        .intent
        .admitted_environment
        .contains(&"OPENAI_API_KEY".to_string()));
    assert!(!contract
        .intent
        .admitted_environment
        .contains(&"GROQ_API_KEY".to_string()));
    // Every provider credential the run asked authority for is granted to the
    // model calls alone, and nothing else the run declares is (bc#9611).
    let in_process = in_process_environment(&contract.intent.secrets);
    assert!(in_process.contains(&"ANTHROPIC_API_KEY".to_string()));
    assert!(in_process.contains(&"OPENAI_API_KEY".to_string()));
    assert!(!in_process.contains(&"PATH".to_string()));
    assert_eq!(in_process.len(), contract.intent.secrets.len());
    assert_eq!(contract.intent.network.len(), 2);
    assert_eq!(contract.network.len(), 2);
    assert_eq!(contract.host_facts.net_policy.allow.len(), 2);
}

/// The session grants an operator's git signing block (bc#9809); the prepared
/// run's intent and authority requirements must name the same variables, or
/// the lease would not cover what the child receives.
#[test]
fn prepared_run_declares_the_git_signing_block_it_grants() {
    let _env_lock = crate::test_support::SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let block = ["GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0"];
    let mut guarded = block.to_vec();
    guarded.push("BURIN_HOME");
    let guard = burin_tui_util::test_env::EnvGuard::new(&guarded);
    let home = tempfile::tempdir().expect("private machine config");
    guard.set("BURIN_HOME", home.path());
    guard.set("GIT_CONFIG_COUNT", "1");
    guard.set("GIT_CONFIG_KEY_0", "user.signingkey");
    guard.set("GIT_CONFIG_VALUE_0", "/nonexistent/id_ed25519");
    let project = tempfile::tempdir().expect("project");
    // Until a folder is trusted its limits take this block's place.
    burin_tui_util::workspace_trust::declare_trusted_for_run(&project.path().to_string_lossy());
    let engine = EngineConfig::default().non_interactive();
    let contract = prepare_fixture(HeadlessPreparedRunConfig {
        intent_id: "git-signing-environment".to_string(),
        project_root: project.path(),
        provider: "bedrock",
        additional_providers: Vec::new(),
        receipt_path: project.path().join("authority.ndjson"),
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
    })
    .expect("prepared run");
    for name in block {
        assert!(contract
            .intent
            .admitted_environment
            .contains(&name.to_string()));
        assert!(contract
            .environment
            .contains(&AuthorityRequirement::Environment {
                name: name.to_string()
            }));
    }
}

#[test]
fn prepared_bedrock_run_grants_sdk_inputs_to_model_calls_only() {
    let _env_lock = crate::test_support::SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "AWS_PROFILE",
        "AWS_ACCESS_KEY_ID",
        "BURIN_HOME",
    ]);
    let home = tempfile::tempdir().expect("private machine config");
    guard.set("BURIN_HOME", home.path());
    guard.set("AWS_PROFILE", "synthetic-profile");
    guard.set("AWS_ACCESS_KEY_ID", "synthetic-access");
    let project = tempfile::tempdir().expect("project");
    let engine = EngineConfig::default().non_interactive();
    let contract = prepare_fixture(HeadlessPreparedRunConfig {
        intent_id: "bedrock-sdk-environment".to_string(),
        project_root: project.path(),
        provider: "bedrock",
        additional_providers: Vec::new(),
        receipt_path: project.path().join("authority.ndjson"),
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
    })
    .expect("prepared Bedrock run");
    assert!(
        contract.intent.secrets.is_empty(),
        "SDK inputs are optional, not API key requirements"
    );
    for name in ["AWS_PROFILE", "AWS_ACCESS_KEY_ID"] {
        assert!(contract
            .intent
            .admitted_environment
            .contains(&name.to_string()));
        assert!(contract.in_process_environment.contains(&name.to_string()));
    }
    let declared = declared_session_environment(
        &contract.intent.admitted_environment,
        &contract.in_process_environment,
    )
    .expect("declared Bedrock environment");
    for name in ["AWS_PROFILE", "AWS_ACCESS_KEY_ID"] {
        assert!(declared.granted_in_process.contains(&name.to_string()));
    }
    let receipt = environment_policy_report(&declared);
    let granted = receipt["granted_in_process"]
        .as_array()
        .expect("grant receipt");
    for name in ["AWS_PROFILE", "AWS_ACCESS_KEY_ID"] {
        assert!(granted.contains(&serde_json::Value::String(name.to_string())));
    }
    let launcher = |name: &str| std::env::var(name).ok();
    let session = harn_vm::security::SessionEnvironment::launch(
        declared.policy.kind,
        declared.policy.grants,
        &launcher,
    )
    .expect("Harn session environment");
    for name in ["AWS_PROFILE", "AWS_ACCESS_KEY_ID"] {
        assert_eq!(
            session.env_exposure_for(name, &|_, _| None).unwrap(),
            launcher(name)
        );
    }
    let child = harn_vm::security::resolve_env(&session, &launcher, &|_, _| None)
        .expect("Harn child environment");
    assert!(!child.contains_key("AWS_PROFILE"));
    assert!(!child.contains_key("AWS_ACCESS_KEY_ID"));
    #[cfg(unix)]
    {
        harn_vm::stdlib::process::set_session_environment(Some(session));
        let output = harn_vm::process_sandbox::session_std_command("/bin/sh")
            .and_then(|mut command| {
                command
                    .current_dir(project.path())
                    .args([
                        "-c",
                        "test -z \"${AWS_PROFILE-}\" && test -z \"${AWS_ACCESS_KEY_ID-}\" && printf SDK_CHILD_WITHHELD",
                    ])
                    .output()
                    .map_err(|error| harn_vm::VmError::Runtime(error.to_string()))
            });
        harn_vm::stdlib::process::set_session_environment(None);
        let output = output.expect("spawn the repository child under the prepared SDK grant");
        assert!(output.status.success());
        assert_eq!(output.stdout, b"SDK_CHILD_WITHHELD");
    }
}

#[test]
fn prepared_process_requirements_use_the_effective_sandbox_profile() {
    // The wrapper preflight asks cargo, and cargo reads the ambient
    // wrapper variables, so preparing a run is now an environment READ.
    // Without this lock a sibling case that sets RUSTC_WRAPPER to a
    // missing path mid-flight makes this one block for its fixture.
    let _env_lock = crate::test_support::SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let project = tempfile::tempdir().expect("project");
    for (choice, expected) in [
        (crate::SandboxProfileChoice::Worktree, "os_hardened"),
        (crate::SandboxProfileChoice::Unrestricted, "unrestricted"),
    ] {
        let mut engine = EngineConfig::default().non_interactive();
        engine.sandbox.profile = choice;
        let contract = prepare_fixture(HeadlessPreparedRunConfig {
            intent_id: format!("prepared-{expected}"),
            project_root: project.path(),
            provider: "openai",
            additional_providers: Vec::new(),
            receipt_path: project.path().join(format!("authority-{expected}.ndjson")),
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
        let profiles = contract
            .process
            .iter()
            .filter_map(|requirement| match requirement {
                AuthorityRequirement::ProcessSandbox { profile, .. } => Some(profile.as_str()),
                _ => None,
            })
            .collect::<Vec<_>>();
        assert!(!profiles.is_empty(), "the process profile census is empty");
        assert!(
            profiles.iter().all(|profile| *profile == expected),
            "prepared authority diverged from the effective profile: {profiles:?}"
        );
        assert_eq!(
            contract.intent.capability_policy.sandbox_profile.as_str(),
            expected
        );
    }
}

/// An unconfined run is IN the process-authority census, saying `none`.
///
/// The census is built from the presets, so an explicitly empty preset set
/// produced no row at all and the run's process authority read as unwritten
/// rather than as deliberately none. Harn's own prepared run writes the
/// `none` row for exactly this case; this is the same answer on Burin's
/// side of the seam.
#[test]
fn an_unconfined_run_records_its_profile_under_the_none_preset() {
    // The wrapper preflight asks cargo, and cargo reads the ambient
    // wrapper variables, so preparing a run is now an environment READ.
    // Without this lock a sibling case that sets RUSTC_WRAPPER to a
    // missing path mid-flight makes this one block for its fixture.
    let _env_lock = crate::test_support::SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let project = tempfile::tempdir().expect("project");
    let mut engine = EngineConfig::default().non_interactive();
    engine.sandbox.profile = crate::SandboxProfileChoice::Unrestricted;
    let contract = prepare_fixture(HeadlessPreparedRunConfig {
        intent_id: "prepared-unconfined-census".to_string(),
        project_root: project.path(),
        provider: "openai",
        additional_providers: Vec::new(),
        receipt_path: project.path().join("authority-unconfined.ndjson"),
        engine: &engine,
        time_budget: Duration::from_secs(30),
        // This test is about the sandbox census, so the ceilings are set
        // wide enough not to refuse the run and become a second subject.
        spend_ceiling: BudgetConfig::default(),
        time_ceiling: Duration::from_secs(30),
        provider_io: false,
        approval_available: true,
        link_requirement: crate::link_probe::LinkRequirement::NotRequired {
            reason: crate::link_probe::LinkNotRequiredReason::NoVerifier,
        },
        cancellation: None,
    })
    .expect("prepared contract");
    let rows = contract
        .process
        .iter()
        .filter_map(|requirement| match requirement {
            AuthorityRequirement::ProcessSandbox { profile, preset } => {
                Some((profile.as_str(), preset.as_str()))
            }
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(
        rows,
        vec![("unrestricted", "none")],
        "an unconfined run states one process row, and it says none"
    );
}

#[test]
fn documented_terminal_receipt_matches_the_harn_contract() {
    // The wrapper preflight asks cargo, and cargo reads the ambient
    // wrapper variables, so preparing a run is now an environment READ.
    // Without this lock a sibling case that sets RUSTC_WRAPPER to a
    // missing path mid-flight makes this one block for its fixture.
    let _env_lock = crate::test_support::SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../docs/replay/examples/prepared-run-demo-terminal.ndjson");
    let row = std::fs::read_to_string(path).expect("documented authority receipt");
    let receipt: RunAuthorityReceipt =
        serde_json::from_str(row.trim()).expect("valid Harn authority receipt");
    assert_eq!(receipt.schema, RUN_AUTHORITY_RECEIPT_SCHEMA);
    assert_eq!(
        receipt.stage,
        harn_vm::prepared_run::AuthorityReceiptStage::Terminal
    );
    assert_eq!(
        receipt.status,
        harn_vm::prepared_run::AuthorityReceiptStatus::Completed
    );
    assert!(receipt.executor_invoked);
    assert!(!receipt.used.is_empty());
    assert!(!receipt.unused.is_empty());
    assert!(receipt.denied.is_empty());
}

/// A run with no ceiling AND no opt-out is still blocked.
///
/// This is the half of bc#8376 that did not change. An operator who turned
/// the ceiling off gets an unbounded run, and the test below asserts that;
/// a configuration that merely produced no number has stated nothing, and
/// Harn's refusal of an incomplete budget is the right answer for it. The
/// two are the same numbers, so this pair is what keeps the new opt-out path
/// from quietly becoming "uncapped whenever nothing was set".
#[tokio::test]
async fn an_unresolved_spend_ceiling_blocks_preparation() {
    let project = tempfile::tempdir().expect("project");
    let receipt_path = project.path().join("authority.ndjson");
    let engine = EngineConfig::default().non_interactive();
    assert!(
        engine.budget.is_unset(),
        "this test needs a run with no resolved ceiling"
    );
    let contract = prepare_fixture(HeadlessPreparedRunConfig {
        intent_id: "burin-uncapped".to_string(),
        project_root: project.path(),
        provider: "openai",
        additional_providers: Vec::new(),
        receipt_path: receipt_path.clone(),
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
    })
    .expect("prepared contract");
    let prepared = PreparedRun::new(
        FixtureExecutor {
            requirements: Vec::new(),
            model_calls: Arc::new(AtomicUsize::new(0)),
        },
        Arc::new(NdjsonAuthorityReceiptSink::new(&receipt_path)),
    );
    let diagnostics = match prepared.prepare(contract.intent, contract.host_facts) {
        PreparationOutcome::Blocked { diagnostics, .. } => diagnostics,
        other => panic!("an uncapped run must be blocked, got {other:?}"),
    };
    let rendered = serde_json::to_string(&diagnostics).expect("diagnostics serialize");
    assert!(
        rendered.contains("spend_microusd"),
        "the refusal must name the missing spend ceiling, got {rendered}"
    );
}

/// THE falsifier for bc#8537, in both directions.
///
/// A run asking to spend more than the machine allows is refused before any
/// tool runs, naming `budget_ceiling`; the identical run asking for less
/// prepares. Neither half is evidence on its own. The refusal alone could
/// come from any other unmet requirement in the envelope, and the success
/// alone was already true before the fix, because every run's plan and
/// ceiling were the same number and `exceeds` returned an empty set for all
/// of them. The pair is what shows the comparison is live.
///
/// On the pre-fix code the first half fails: `HeadlessPreparedRunConfig`
/// had no ceiling to state, the host borrowed the plan's own budget, and a
/// five-dollar request under a one-dollar ceiling prepared happily.
#[tokio::test]
async fn a_plan_over_the_ceiling_is_refused_and_one_under_it_prepares() {
    fn prepare_at(requested_usd: f64, allowed_usd: f64) -> PreparationOutcome {
        // The wrapper preflight asks cargo, and cargo reads the ambient
        // wrapper variables, so preparing a run is now an environment READ.
        // Without this lock a sibling case that sets RUSTC_WRAPPER to a
        // missing path mid-flight makes this one block for its fixture.
        let _env_lock = crate::test_support::SANDBOX_ENV_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let project = tempfile::tempdir().expect("project");
        let receipt_path = project.path().join("authority.ndjson");
        let mut engine = EngineConfig::default().non_interactive();
        engine.budget = BudgetConfig {
            max_cost_usd: Some(requested_usd),
            max_tokens: None,
            source: SpendCeilingSource::ProcessEnvironment(SpendDimensions::Cost),
        };
        let contract = prepare_fixture(HeadlessPreparedRunConfig {
            intent_id: format!("burin-ceiling-{requested_usd}-{allowed_usd}"),
            project_root: project.path(),
            provider: "openai",
            additional_providers: Vec::new(),
            receipt_path: receipt_path.clone(),
            engine: &engine,
            time_budget: Duration::from_secs(30),
            spend_ceiling: BudgetConfig {
                max_cost_usd: Some(allowed_usd),
                max_tokens: None,
                source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
            },
            time_ceiling: Duration::from_secs(30),
            provider_io: true,
            approval_available: true,
            cancellation: None,
            link_requirement: crate::link_probe::LinkRequirement::NotRequired {
                reason: crate::link_probe::LinkNotRequiredReason::NoVerifier,
            },
        })
        .expect("prepared contract");
        let prepared = PreparedRun::new(
            FixtureExecutor {
                requirements: Vec::new(),
                model_calls: Arc::new(AtomicUsize::new(0)),
            },
            Arc::new(NdjsonAuthorityReceiptSink::new(&receipt_path)),
        );
        prepared.prepare(contract.intent, contract.host_facts)
    }

    let outcome = prepare_at(5.0, 1.0);
    let error = super::preparation_error(outcome);
    let refusal = error
        .downcast_ref::<PreparedRunError>()
        .expect("typed refusal");
    let diagnostics = match &refusal.0 {
        PreparationOutcome::Blocked {
            diagnostics,
            receipt,
        } => {
            assert!(receipt.is_some(), "retain the owning authority receipt");
            diagnostics
        }
        other => panic!("a plan over the ceiling must be refused, got {other:?}"),
    };
    let rendered = serde_json::to_string(&diagnostics).expect("diagnostics serialize");
    assert!(
        rendered.contains("budget_ceiling"),
        "the refusal must name the ceiling it compared against, got {rendered}"
    );

    // The direction control. Same envelope, same everything, one number
    // moved below the ceiling, and the refusal is gone.
    assert!(
        !matches!(prepare_at(0.5, 1.0), PreparationOutcome::Blocked { .. }),
        "a plan under the ceiling must not be refused by the budget gate"
    );
}

/// The regression this repository's own review workflow found (bc#8537).
///
/// A runner with no config file has the PRODUCT DEFAULT ceiling, which
/// nobody chose, and the review job has always asked for $1.50 through
/// `BURIN_SPEND_LIMIT_USD`. Holding a request to a ceiling nobody stated
/// refused that job outright, and it would refuse every caller that has
/// ever raised the limit for one run on an unconfigured machine.
///
/// The gate still binds where an operator wrote a ceiling down, which
/// `a_plan_over_the_ceiling_is_refused_and_one_under_it_prepares` asserts
/// with a `UserConfig` ceiling. This is the other half: without it that test
/// would pass while the product refused ordinary runs.
#[test]
fn an_unstated_default_ceiling_yields_to_an_explicit_request() {
    let requested = BudgetConfig {
        max_cost_usd: Some(1.5),
        max_tokens: None,
        source: SpendCeilingSource::ProcessEnvironment(SpendDimensions::Cost),
    };
    let product_default = BudgetConfig {
        max_cost_usd: Some(1.0),
        max_tokens: None,
        source: SpendCeilingSource::ProductDefault,
    };
    assert_eq!(
        product_default.ceiling_for(requested).max_cost_usd,
        Some(1.5),
        "a ceiling nobody set must not refuse a figure the operator named"
    );

    // The negative control, and the reason this is not simply "the request
    // always wins": the same request against a ceiling someone DID write
    // down keeps that ceiling, so the refusal above stays reachable.
    let stated = BudgetConfig {
        source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
        ..product_default
    };
    assert_eq!(
        stated.ceiling_for(requested).max_cost_usd,
        Some(1.0),
        "a stated ceiling still bounds the request"
    );

    // An opt-out is a statement too, and it authorizes more than any
    // request, so it must not be replaced by one.
    let opted_out = BudgetConfig {
        max_cost_usd: None,
        max_tokens: None,
        source: SpendCeilingSource::OptedOut(SpendOptOutOwner::UserConfig),
    };
    assert!(opted_out.ceiling_for(requested).is_opted_out());
}

/// The ceiling and the request are resolved from different layers, which is
/// the property that makes the gate above reachable at all.
///
/// `persisted_ceiling_from` deliberately drops the process overrides that
/// `resolve_from` applies. If a later edit routes both through one resolver
/// they become equal again and the gate silently stops refusing anything,
/// with every test above still passing because they hand the two values in
/// by hand.
#[test]
fn a_process_override_moves_the_request_and_never_the_ceiling() {
    let _guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_SPEND_LIMIT_USD",
        "BURIN_SPEND_LIMIT_TOKENS",
    ]);
    std::env::set_var("BURIN_SPEND_LIMIT_USD", "5");
    std::env::remove_var("BURIN_SPEND_LIMIT_TOKENS");

    let persisted = burin_tui_util::agent_config::ResolvedSpendingLimits {
        max_cost_usd: Some(1.0),
        max_tokens: None,
        source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
    };
    let requested = BudgetConfig::resolve_from(persisted).expect("resolve");
    let ceiling = BudgetConfig::persisted_ceiling_from(persisted);
    assert_eq!(
        requested.max_cost_usd,
        Some(5.0),
        "the override is a request"
    );
    assert_eq!(
        ceiling.max_cost_usd,
        Some(1.0),
        "and never raises the ceiling"
    );
}

/// bc#8377: the declared spend ceiling must be a read-back of the resolved
/// policy. This fails on the pre-fix code, which wrote `1_000_000` for BOTH
/// of these cases, so an uncapped run and a one-dollar run were byte-identical
/// in the receipt.
#[test]
fn the_declared_spend_ceiling_is_a_read_back_not_a_literal() {
    let time_budget = Duration::from_secs(30);

    let configured = run_budget(
        BudgetConfig {
            max_cost_usd: Some(5.0),
            max_tokens: None,
            source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
        },
        time_budget,
    );
    assert_eq!(configured.spend_microusd, Some(5_000_000));

    // A run that configured nothing declares NO ceiling; it must not borrow
    // the shape of a bounded one. This is NOT the opt-out case, which the
    // next test covers, and the two differ only in `source`.
    let never_configured = run_budget(
        BudgetConfig {
            max_cost_usd: None,
            max_tokens: None,
            source: SpendCeilingSource::ProductDefault,
        },
        time_budget,
    );
    assert_eq!(never_configured.spend_microusd, None);
    assert_ne!(never_configured.spend_microusd, Some(1_000_000));

    // What a receipt READER sees is the serialized form, and that is where
    // the old literal did its damage. The key must be absent, not zero and
    // not a number, so Harn's incomplete-budget refusal still fires.
    let written = serde_json::to_value(&never_configured).expect("run budget serializes");
    assert!(
        written.get("spend_microusd").is_none(),
        "a run that configured no ceiling must record none, got {written}"
    );
    let bounded = serde_json::to_value(&configured).expect("run budget serializes");
    assert_eq!(bounded["spend_microusd"], serde_json::json!(5_000_000));
}

/// THE FALSIFIER for bc#8376. An explicit opt-out declares a complete budget
/// and therefore runs, where before it produced an incomplete one and the
/// headless agent refused to start.
///
/// The direction control is in the same test on purpose: the two inputs
/// differ only in `source`, so a fix that made every uncapped run complete
/// its declaration would pass the first assertion and fail the second.
#[test]
fn an_explicit_opt_out_declares_a_complete_budget_and_a_silent_one_does_not() {
    let time_budget = Duration::from_secs(30);

    let opted_out = run_budget(
        BudgetConfig {
            max_cost_usd: None,
            max_tokens: None,
            source: SpendCeilingSource::OptedOut(SpendOptOutOwner::UserConfig),
        },
        time_budget,
    );
    assert_eq!(
        opted_out.spend_microusd,
        Some(OPTED_OUT_SPEND_MICROUSD),
        "an operator who turned the ceiling off must get a run, not a refusal"
    );

    let never_configured = run_budget(
        BudgetConfig {
            max_cost_usd: None,
            max_tokens: None,
            source: SpendCeilingSource::ProductDefault,
        },
        time_budget,
    );
    assert_eq!(
        never_configured.spend_microusd, None,
        "only an explicit opt-out authorizes an unbounded run"
    );
}

/// The sentinel must not be mistakable for a ceiling somebody chose, and the
/// receipt must not require a reader to notice its magnitude.
#[test]
fn the_opt_out_sentinel_is_stated_in_the_receipt_and_not_left_to_be_inferred() {
    let opted_out = BudgetConfig {
        max_cost_usd: None,
        max_tokens: None,
        source: SpendCeilingSource::OptedOut(SpendOptOutOwner::UserConfig),
    };
    let report = crate::spend_ceiling_report(&opted_out);
    assert_eq!(report["armed"], serde_json::json!(false));
    assert_eq!(report["opted_out"], serde_json::json!(true));
    assert_eq!(report["max_cost_usd"], serde_json::Value::Null);
    assert!(
        report["source"]
            .as_str()
            .is_some_and(|source| source.contains("enabled")),
        "the receipt must name the setting to edit, got {report}"
    );

    let armed = crate::spend_ceiling_report(&BudgetConfig {
        max_cost_usd: Some(1.0),
        max_tokens: None,
        source: SpendCeilingSource::ProductDefault,
    });
    assert_eq!(armed["armed"], serde_json::json!(true));
    assert_eq!(armed["opted_out"], serde_json::json!(false));
    assert_eq!(armed["max_cost_usd"], serde_json::json!(1.0));
}

#[path = "run_authority/pipeline_environment_tests.rs"]
mod pipeline_environment_reads;

/// bc#9611: a provider credential the run grants reaches the run's own model
/// calls and no child process.
///
/// Built through `session_grant_spec`, the one decision both the `session/new`
/// declaration and the engine thread's install use, then launched and spawned
/// through Harn's own seams, so the child here is composed exactly as a tool
/// command's is. The names match nothing in Harn's sensitive-name denylist:
/// a `*_API_KEY` name would be stripped by that backstop whatever the grant
/// said, and the test would measure the denylist instead of the audience.
///
/// Three legs, all from one spawned child plus the in-process reader:
/// the provider name is withheld from the child (the invariant), a
/// session-wide name in the same policy reaches it (the child was not simply
/// handed nothing), and Harn's in-process reader still resolves the provider
/// name (the model calls can still authenticate).
#[cfg(unix)]
#[test]
fn a_granted_provider_credential_reaches_model_calls_and_no_child_process() {
    const PROVIDER: &str = "BURIN_9611_PROVIDER_HANDLE";
    const SESSION: &str = "BURIN_9611_SESSION_HANDLE";
    let launcher: BTreeMap<String, String> = [
        (PROVIDER.to_string(), "burin-9611-provider".to_string()),
        (SESSION.to_string(), "burin-9611-session".to_string()),
    ]
    .into();
    let in_process = vec![PROVIDER.to_string()];
    let specs = vec![
        session_grant_spec(PROVIDER, &in_process),
        session_grant_spec(SESSION, &in_process),
    ];
    let environment = harn_vm::security::SessionEnvironment::launch(
        harn_vm::security::EnvironmentPolicyKind::Granted,
        specs,
        &|name| launcher.get(name).cloned(),
    )
    .expect("an env-sourced granted policy must launch");

    let in_process_value = environment
        .env_exposure_for(PROVIDER, &|_, _| None)
        .expect("in-process reader");

    // Each probe prints a word on both branches and never the value, so an
    // empty report means no child ran rather than reading as a withholding.
    let probe = |name: &str| {
        format!(
            "if [ -n \"${{{name}}}\" ]; then echo {name}=REACHED; else echo {name}=WITHHELD; fi"
        )
    };
    harn_vm::stdlib::process::set_session_environment(Some(environment));
    let output =
        harn_vm::process_sandbox::session_std_command("/bin/sh").and_then(|mut command| {
            command
                .arg("-c")
                .arg(format!("{}; {}", probe(PROVIDER), probe(SESSION)))
                .output()
                .map_err(|error| harn_vm::VmError::Runtime(error.to_string()))
        });
    harn_vm::stdlib::process::set_session_environment(None);
    let output = output.expect("spawn the probe child under the session policy");
    let report = String::from_utf8(output.stdout).expect("utf8 report");

    assert!(
        report.contains(&format!("{SESSION}=REACHED")),
        "the session-wide control did not reach the child, so the child proves \
         nothing about the provider name; child reported: {report:?}"
    );
    assert!(
        report.contains(&format!("{PROVIDER}=WITHHELD")),
        "a granted provider credential reached a spawned child; child reported: {report:?}"
    );
    assert_eq!(
        in_process_value.as_deref(),
        Some("burin-9611-provider"),
        "Harn's in-process reader must still resolve the provider credential"
    );
}

/// Both hosts decide from one list of names; a name that drifts on either side
/// fails here or in the IDE's matching test.
#[test]
fn credential_shaped_names_match_the_shared_list() {
    use harn_vm::security::GrantSourceSpec;
    let names: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../test-fixtures/credential-environment-names.json"
    ))
    .unwrap();
    let list = |key: &str| -> Vec<String> {
        let list: Vec<String> = serde_json::from_value(names[key].clone()).unwrap();
        assert!(!list.is_empty(), "{key} tests nothing");
        list
    };
    for name in list("credential") {
        let var = name.clone();
        assert_eq!(
            session_grant_spec(&name, &[]).source,
            GrantSourceSpec::SecretEnv { var: var.clone() }
        );
        assert_eq!(
            session_grant_spec(&name, std::slice::from_ref(&name)).source,
            GrantSourceSpec::Env { var },
            "no child holds an in-process grant"
        );
    }
    for name in list("ordinary") {
        let var = name.clone();
        assert_eq!(
            session_grant_spec(&name, &[]).source,
            GrantSourceSpec::Env { var }
        );
    }
}
