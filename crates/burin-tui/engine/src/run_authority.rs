//! Burin's projection into Harn-owned prepared-run authority.
//!
//! This module observes product facts and builds one typed Harn intent. It does
//! not evaluate paths, destinations, or approval rules itself; Harn's canonical
//! evaluators prepare and dispatch the resulting lease.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Result};
use harn_vm::harness_net::{NetPolicy, NetPolicyDefault, NetPolicyRule, OnViolation};
use harn_vm::llm_config::{auth_env_names, provider_config};
pub use harn_vm::orchestration::ToolPermissionDecider;
use harn_vm::orchestration::{CapabilityPolicy, ToolApprovalPolicy};
use harn_vm::prepared_run::ToolchainProbeRequirement;
use harn_vm::prepared_run::{
    ApprovalAvailability, HostFacts, NetworkRequirement, RunApprovalPolicy, RunAuthorityPosture,
    RunBudget, RunIntent, RunInteractivity, RuntimeContractProvenance, SecretBrokerFacts,
    SecretConsumerBinding, SecretConsumerKind, SecretReference, SecretRequirement,
    SecretSourceKind, WorkspaceTrust, RUN_AUTHORITY_PLAN_SCHEMA,
};
pub use harn_vm::prepared_run::{
    AuthorityLease, AuthorityRequirement, AuthorityUse, ExecutionOutcome,
    NdjsonAuthorityReceiptSink, PreparationOutcome, PreparedRun, PreparedRunExecutor,
    RunAuthorityReceipt, ToolchainDiscoveryOutcome,
};

use crate::compiler_wrapper::{
    preflight_for_project, CompilerCache, OutputDirectoryProbe, WrapperProbe,
};
use crate::link_probe::LinkProbe;
pub use crate::link_probe::{LinkNotRequiredReason, LinkRequirement};
use crate::provider_configuration::network_requirement;
use crate::{BudgetConfig, EngineConfig};

mod git_signing;
mod host_environment;
pub(crate) use host_environment::host_runtime_environment_names;
#[cfg(test)]
use host_environment::HOST_RUNTIME_ENVIRONMENT;
use host_environment::{host_runtime_consumer, host_runtime_reason, EnvironmentConsumer};
mod session_environment_params;
pub use git_signing::GitSigningOverride;
pub(crate) use session_environment_params::declared_session_environment_with_launcher;
pub use session_environment_params::{
    inherited_session_environment, session_load_params_with_environment,
    session_new_params_with_environment,
};

/// Validate the selected provider's effective endpoint before a privacy preview.
/// The same captured environment, Harn resolver and typed validator also build
/// the later run authority, so a malformed URL never masquerades as an unknown
/// data-handling policy.
pub fn validate_provider_endpoint(project_root: &Path, provider_name: &str) -> Result<()> {
    let launcher = crate::transport::provider_launcher_environment(
        project_root,
        harn_vm::security::LauncherEnvironment::capture(),
        true,
    )?;
    let Some(provider) = provider_config(provider_name) else {
        // Harn's admission preview owns the unknown-provider refusal.
        return Ok(());
    };
    let endpoint = session_environment_params::provider_base_url(&provider, &launcher)?;
    network_requirement(provider_name, &endpoint)?;
    Ok(())
}

/// Every credential variable the linked catalog can name, across providers.
///
/// Used by the enumeration test to prove the "the catalog supplies it"
/// exemptions describe a real mechanism rather than a hope. Names only: this
/// reads the catalog's declared `auth_env` spellings and never a value.
#[cfg(test)]
pub(crate) fn provider_auth_env_names() -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    for name in harn_vm::llm_config::provider_names() {
        let Some(provider) = provider_config(&name) else {
            continue;
        };
        names.extend(auth_env_names(&provider.auth_env));
        if let Some(base_url) = provider.base_url_env.as_ref() {
            names.insert(base_url.clone());
        }
    }
    names
}

/// A run's declared environment list, turned into the typed policy Harn
/// resolves at its session launch boundary, plus the name census that makes
/// the decision inspectable.
///
/// Names only. Nothing here ever carries a value.
#[derive(Clone, Debug)]
pub struct DeclaredSessionEnvironment {
    /// The `environmentPolicy` block to send on `session/new`. Harn owns the
    /// shape and the launch; Burin only declares.
    pub policy: harn_serve::adapters::acp::AcpSessionEnvironmentConfig,
    /// Declared names that resolved to a value and were granted, sorted.
    pub granted: Vec<String>,
    /// The subset of `granted` that only Harn's own process reads, sorted:
    /// provider credentials for the run's model calls. No child holds these,
    /// so they also appear in `dropped`.
    pub granted_in_process: Vec<String>,
    /// Declared names that were absent from the launcher environment, sorted.
    /// A provider credential here is why a run cannot authenticate; it reads
    /// as an omission rather than as a later authentication error.
    pub absent: Vec<String>,
    /// Every name a child of this session WILL hold, sorted: Harn's own
    /// allowlist filtered against the launcher, plus the grants above.
    ///
    /// Computed by asking Harn's resolver, so it is a prediction made by the
    /// owner of the rule rather than a second copy of it. It is also the only
    /// field a reader can check against a real child: `dropped` says what the
    /// host believes it withheld, and a host can believe that while the child
    /// holds the name anyway.
    pub admitted: Vec<String>,
    /// Launcher names the child will NOT see, sorted. This is the census the
    /// scrub decision is read from.
    pub dropped: Vec<String>,
    /// The child's environment, name to value, from Harn's resolver. Project
    /// a child from this: launcher minus `dropped` keeps the launcher's value
    /// for a name a literal grant restates (bc#10392).
    pub child_environment: BTreeMap<String, String>,
    /// What became of the launcher's per-process git signing override.
    pub git_signing: GitSigningOverride,
}

/// Build the `session/new` environment policy for a run's declared variable
/// list.
///
/// The declared list has existed for a while as `RunIntent::admitted_environment`
/// and as an authority requirement a reviewer can read. Nothing sent it to
/// Harn, so it described the run without constraining it: with no
/// `environmentPolicy` on `session/new` Harn defaults the session to
/// `inherited`, and the agent's children got the launching shell whole — every
/// credential in it included, in the one process that executes model-authored
/// tool calls.
///
/// A `granted` policy is what makes the declaration binding: the child sees
/// Harn's own environment allowlist plus exactly these names, and nothing else.
///
/// Three details are load-bearing rather than incidental.
///
/// An env-source grant whose variable is unset fails the whole session launch,
/// and a local-model run legitimately has no provider credentials in its
/// environment. So an absent name is skipped rather than granted, and recorded.
///
/// Names Harn's allowlist already admits are granted anyway. Filtering them out
/// here would mean reimplementing Harn's admission rule, including its
/// platform-specific casing, in a second place. One rule in one owner is worth
/// a few redundant grants that resolve to the same value.
///
/// The dropped census is computed by asking [`harn_vm::security::resolve_env`]
/// — the same resolver Harn's own spawn seam uses — what the child will hold,
/// and subtracting that from the launcher's names. A hand-written list of
/// "things we scrub" would be a second copy of the policy, and would go stale
/// the first time Harn's allowlist changed.
///
/// Standalone callers capture their launch environment here. Engine startup
/// passes its workspace, replay, and SDK snapshot to the same owning resolver
/// before starting its thread, so the declared census and session use identical
/// inputs.
///
/// `in_process` names the declared variables only Harn's own process may read:
/// the provider credentials from [`in_process_environment`]. They are granted
/// with [`harn_vm::security::GrantAudience::InProcess`], so the run's model
/// calls authenticate and no child the session starts holds them.
pub fn declared_session_environment(
    admitted_environment: &[String],
    in_process: &[String],
) -> Result<DeclaredSessionEnvironment> {
    declared_session_environment_with_launcher(
        admitted_environment,
        in_process,
        &harn_vm::security::LauncherEnvironment::capture(),
        None,
    )
}

/// The provider credential names a run declares, from its own secret
/// requirements.
///
/// These are the names Harn's in-process model calls read and no child needs.
/// Read from the typed requirements rather than recomputed from the catalog,
/// so the names a run treats as provider credentials are exactly the ones it
/// asked authority for.
pub fn in_process_environment(secrets: &[SecretRequirement]) -> Vec<String> {
    let mut names: Vec<String> = secrets
        .iter()
        .filter(|secret| secret.consumer.kind == SecretConsumerKind::Provider)
        .filter_map(|secret| secret.consumer.environment_name.clone())
        .collect();
    names.sort();
    names.dedup();
    names
}

/// Whether a launcher variable's name marks its value as a credential. The IDE
/// declares the same list; `test-fixtures/credential-environment-names.json`
/// holds both to it.
fn names_a_credential(name: &str) -> bool {
    let name = name.to_ascii_uppercase();
    [
        "TOKEN",
        "SECRET",
        "PASSWORD",
        "API_KEY",
        "OAUTH_KEY",
        "HEADERS",
        "PRIVATE_KEY",
    ]
    .iter()
    .any(|fragment| name.contains(fragment))
}

/// The one grant a declared name becomes, for both the `session/new`
/// declaration and the engine thread's spawn-seam install.
///
/// A name in `in_process` reaches Harn's own readers (provider authentication
/// for the run's model calls, `harness.env`) and no spawned child: no tool
/// command, verifier, hook, MCP stdio server, or ACP provider (bc#9611). Every
/// other declared name reaches the whole session, and one shaped like a
/// credential is declared secret so Harn filters its value from child output.
pub(crate) fn session_grant_spec(
    name: &str,
    in_process: &[String],
) -> harn_vm::security::GrantSpec {
    use harn_vm::security::{GrantAudience, GrantSourceSpec};
    let var = name.to_string();
    let (expose_to, source) = if in_process.iter().any(|candidate| candidate == name) {
        (GrantAudience::InProcess, GrantSourceSpec::Env { var })
    } else if names_a_credential(name) {
        (GrantAudience::Session, GrantSourceSpec::SecretEnv { var })
    } else {
        (GrantAudience::Session, GrantSourceSpec::Env { var })
    };
    harn_vm::security::GrantSpec {
        name: name.to_string(),
        source,
        expose_as_env: Some(name.to_string()),
        for_command: None,
        expose_to,
    }
}

/// The turn envelope's account of the environment decision, by name.
///
/// This is the inspectable half of the scrub: a reader who wants to know why a
/// tool could not see a variable finds it named in `dropped`, and a reader
/// debugging an authentication failure finds the credential named in
/// `declared_absent`. Values never appear.
pub fn environment_policy_report(declared: &DeclaredSessionEnvironment) -> serde_json::Value {
    let absent: Vec<serde_json::Value> = declared
        .absent
        .iter()
        .map(|name| match host_runtime_reason(name) {
            // A host-runtime name is unset because nothing set it, and the
            // table already knows what that costs this run. Saying so here is
            // the difference between a reader seeing a bare name and seeing
            // why the run will behave the way it is about to.
            Some(reason) => serde_json::json!({
                "name": name,
                "cost": reason,
                "read_by": host_runtime_consumer(name).map_or("host", |consumer| match consumer {
                    EnvironmentConsumer::Pipeline => "pipeline",
                    EnvironmentConsumer::RuntimeOrChild => "runtime_or_child",
                }),
            }),
            // Everything else on the declared list came from the provider
            // catalog's own credential and endpoint names, so the cost is the
            // same one every time and the catalog, not this table, owns it.
            None => serde_json::json!({
                "name": name,
                "cost": "a provider credential or endpoint this run's model route named",
            }),
        })
        .collect();
    serde_json::json!({
        "policy": declared.policy.kind.as_str(),
        "granted": declared.granted,
        "granted_in_process": declared.granted_in_process,
        "admitted": declared.admitted,
        "admitted_count": declared.admitted.len(),
        "declared_absent": absent,
        "dropped": declared.dropped,
        "dropped_count": declared.dropped.len(),
        "git_signing": declared.git_signing.report(),
    })
}

/// The compiler wrapper this run depends on, expressed as the typed probe
/// Harn already validates.
///
/// The declaration goes in the intent whether or not the wrapper works; the
/// HOST facts carry it only when Cargo could execute it. That asymmetry is the
/// whole mechanism. Harn's preparation compares the two and, when the intent
/// needs a probe the host cannot supply, blocks the run with a named
/// diagnostic before the executor starts and therefore before any model call.
///
/// `command` is Cargo's own rendering of what it tried and failed to run, so
/// the refusal shows the person the string Cargo shows them rather than a
/// paraphrase. A category id would be the same for everyone and would tell
/// them nothing they can act on.
///
/// Nothing here runs the wrapper itself. `PreparedRun::discover_toolchain`
/// exists and executes a probe AFTER readiness to widen a lease; Burin
/// deliberately does not widen, and this does not call it.
fn compiler_wrapper_probe(
    command: &str,
    outcome: &str,
    project_root: &Path,
    neutralised_outcome: &str,
) -> ToolchainProbeRequirement {
    ToolchainProbeRequirement {
        // Both of Cargo's own facts, and both probes. The command alone reads
        // the same for a wrapper that is absent and one that is present and
        // refusing, and those need different fixes. The second probe matters
        // more: a refusal that named only the wrapper would send the person
        // to fix a wrapper when the build also fails without one.
        probe_id: format!(
            "the Rust compiler wrapper Cargo resolved, which it could not run: {command} \
             {outcome}. Building without any wrapper did not help either: \
             {neutralised_outcome}"
        ),
        executable: command.to_string(),
        arguments: vec!["--version".to_string()],
        working_directory: project_root.to_string_lossy().into_owned(),
        read_root_ceiling: project_root.to_string_lossy().into_owned(),
    }
}

/// The refusal for a wrapper that is denied a local socket.
///
/// Separate from [`compiler_wrapper_probe`] because the person's next move is
/// different. A wrapper that cannot be executed is theirs to install or fix. A
/// wrapper that works everywhere except inside the run's confinement is not
/// broken at all, and telling them to fix it would send them looking for a
/// fault that is not there.
fn compiler_wrapper_loopback_probe(
    command: &str,
    outcome: &str,
    project_root: &Path,
    neutralised_outcome: &str,
) -> ToolchainProbeRequirement {
    ToolchainProbeRequirement {
        probe_id: format!(
            "the Rust compiler wrapper Cargo resolved runs only with a local network socket, \
             which this run's confinement denies: {command} {outcome}. It is not broken; a \
             compiler cache reaches its own server over TCP loopback. The run tried to build \
             without any wrapper instead, and that did not work either: {neutralised_outcome}"
        ),
        executable: command.to_string(),
        arguments: vec!["--version".to_string()],
        working_directory: project_root.to_string_lossy().into_owned(),
        read_root_ceiling: project_root.to_string_lossy().into_owned(),
    }
}

pub struct HeadlessPreparedRunConfig<'a> {
    pub intent_id: String,
    pub project_root: &'a Path,
    pub provider: &'a str,
    /// Explicit model-call routes beyond the actor, such as a pinned reviewer.
    pub additional_providers: Vec<String>,
    pub receipt_path: PathBuf,
    pub engine: &'a EngineConfig,
    pub time_budget: Duration,
    /// What the machine's persisted configuration allows this run to spend.
    ///
    /// A DIFFERENT fact from `engine.budget`, which is what this invocation
    /// asked for. Harn compares the two and refuses a plan that asks for more
    /// than the host permits; while Burin passed one value as both, that
    /// comparison was a value against itself and could never refuse (bc#8537).
    pub spend_ceiling: BudgetConfig,
    /// The longest run the host will authorize, whatever this invocation asked
    /// for. Burin's only such bound today is Harn's signed-millisecond
    /// representation limit, which the `--timeout` flag also rejects up front;
    /// stating it here keeps the ceiling a real bound in both dimensions rather
    /// than a copy of the request in one of them.
    pub time_ceiling: Duration,
    pub provider_io: bool,
    pub approval_available: bool,
    /// The host's operator stop, observed before preparation can spawn a child.
    pub cancellation: Option<Arc<std::sync::atomic::AtomicBool>>,
    /// Whether this run declared that it must produce an executable, and when
    /// it did not, why nobody asked.
    ///
    /// One typed field, set once at the seam that owns the run's shape, and
    /// read here without re-deriving it. Never a command string and never an
    /// environment variable: a consumer that re-derives the answer is a second
    /// owner of it, and two owners of one decision disagree eventually
    /// (#9079).
    pub link_requirement: LinkRequirement,
}

pub struct PreparedHeadlessCodingRun {
    pub launch: crate::PreparedEngineLaunch,
    pub intent: RunIntent,
    /// Provider inputs visible to Harn's model calls, but not spawned children.
    pub in_process_environment: Vec<String>,
    pub host_facts: HostFacts,
    /// Whether this run must build without the machine's compiler cache.
    ///
    /// The decision is projected onto this run's launcher, without changing
    /// the process environment or the next run's compiler cache.
    pub neutralise_compiler_wrapper: bool,
    /// What the build preflight measured, as `burin.build_preflight.v1`.
    /// See [`build_preflight_report`].
    pub build_preflight: serde_json::Value,
    pub filesystem_read: Vec<AuthorityRequirement>,
    pub filesystem_write: AuthorityRequirement,
    pub process: Vec<AuthorityRequirement>,
    pub environment: Vec<AuthorityRequirement>,
    pub network: Vec<AuthorityRequirement>,
    pub secrets: Vec<AuthorityRequirement>,
}

/// The authority ceiling a prepared run executes under, for one project root.
///
/// One constructor for every caller that has to answer a question about the
/// run's own confinement: the prepared run itself, its build preflight, and
/// `burin headless sandbox probe`. A probe that built its own policy would
/// measure a second opinion of the run, not the run.
pub(crate) fn run_capability_policy(
    engine: &EngineConfig,
    project_root: &str,
    provider_io: bool,
) -> CapabilityPolicy {
    let resolved_sandbox = crate::sandbox::acp_sandbox_config(
        engine.sandbox.clone(),
        &engine.llm_mock.read_only_roots(),
        Path::new(project_root),
    );
    // The released Harn currently sees every field below; source repins may
    // add defaulted policy dimensions before Burin updates its pin.
    #[allow(clippy::needless_update)]
    CapabilityPolicy {
        tools: vec!["look".to_string(), "edit".to_string(), "run".to_string()],
        // Harn's own capability vocabulary, the one its process-sandbox seam
        // reads: a child spawned under a policy whose capabilities are
        // restricted gets its write grants — the workspace root, the
        // toolchain caches, every preset — only if `workspace` grants
        // `write_text` or `delete`. This used to say `fs: [read, write]`, a
        // spelling Harn has never had, so every child spawned under this
        // policy was confined with no write grant at all. Nothing the run
        // executes is spawned under it (the session's own policy comes from
        // the ACP sandbox config), but the build preflight is, and it had
        // therefore been answering `Unmeasured` on every confined run since
        // it was written: cargo could not create its own output directory
        // inside the project. Measured on 2026-09-20 on macOS, where the
        // positive control for bc#8865 refused a build inside the project
        // root until this was respelled. The same vocabulary Burin's tool
        // annotations declare in `pipelines/lib/tools/annotations.harn`.
        capabilities: BTreeMap::from([
            (
                "workspace".to_string(),
                vec![
                    "read_text".to_string(),
                    "list".to_string(),
                    "exists".to_string(),
                    "write_text".to_string(),
                    "delete".to_string(),
                ],
            ),
            ("process".to_string(), vec!["exec".to_string()]),
        ]),
        workspace_roots: vec![project_root.to_string()],
        read_only_roots: resolved_sandbox.read_only_roots,
        side_effect_level: Some(if provider_io { "network" } else { "workspace" }.to_string()),
        recursion_limit: Some(2),
        tool_arg_constraints: Vec::new(),
        tool_annotations: BTreeMap::new(),
        // The same typed profile passed to the ACP server is also the prepared
        // run's authority ceiling. The sandbox seam owns this mapping once.
        sandbox_profile: resolved_sandbox
            .requested_profile
            .expect("Burin always states its resolved sandbox profile"),
        // `.into()` rather than a bare move, because Harn is free to change how
        // it stores this policy and has: it boxed the field to keep stack
        // frames small, and unboxing it again failed Harn's own stack-frame
        // budget. `Box<T>: From<T>` and the reflexive `From<T> for T` both
        // apply, so this one expression compiles against either representation
        // and Burin stops being broken by a choice it does not own.
        #[allow(clippy::useless_conversion)]
        process_sandbox: resolved_sandbox.process.into(),
        ..CapabilityPolicy::default()
    }
}

/// Refuse a path this run's own file builtins could not write.
///
/// A deliverable the host names before the run, such as a review receipt, is
/// written by the pipeline under the run's confinement. Asked only at the end,
/// an unwritable destination cost a full model budget before anyone heard
/// about it (bc#9594). Asked here, it is the same answer the run would get:
/// the policy is [`run_capability_policy`]'s and the decision is Harn's own
/// path-scope check, so this never holds a second copy of the rule.
///
/// The error names the path as Harn resolved it and the roots it may write.
pub fn refuse_unwritable_run_path(
    engine: &EngineConfig,
    project_root: &Path,
    path: &Path,
) -> std::result::Result<(), String> {
    let project_root = project_root
        .canonicalize()
        .unwrap_or_else(|_| project_root.to_path_buf());
    let policy = run_capability_policy(engine, &project_root.to_string_lossy(), false);
    harn_vm::orchestration::push_execution_policy(policy);
    let _restore = crate::compiler_wrapper::PushedPolicy;
    harn_vm::process_sandbox::check_fs_path_scope(
        path,
        harn_vm::process_sandbox::FsAccess::Write,
    )
    .map_err(|violation| {
        let roots = violation
            .roots
            .iter()
            .map(|root| root.display().to_string())
            .collect::<Vec<_>>()
            .join(", ");
        format!(
            "{} is outside what this run may write (the {} sandbox profile writes only under: {roots})",
            violation.attempted.display(),
            engine.sandbox.profile.as_str(),
        )
    })
}

pub fn prepared_headless_coding_run(
    config: HeadlessPreparedRunConfig<'_>,
) -> Result<PreparedHeadlessCodingRun> {
    prepared_headless_coding_run_with_inputs(
        config,
        None,
        &crate::build_probe_runtime::BuildProbeRuntime::default(),
    )
}

pub(crate) fn prepared_headless_coding_run_with_inputs(
    config: HeadlessPreparedRunConfig<'_>,
    launch_inputs: Option<crate::PreparedEngineLaunch>,
    probe_runtime: &crate::build_probe_runtime::BuildProbeRuntime,
) -> Result<PreparedHeadlessCodingRun> {
    if harn_vm::security::session_environment::current_session_environment().is_some() {
        return Err(anyhow!(
            "a new headless run must be prepared outside an active session"
        ));
    }
    let _interrupt = config
        .cancellation
        .as_ref()
        .map(|token| harn_vm::op_interrupt::install(Some(token.clone()), None));
    // Canonical, because this string becomes the run's workspace root and the
    // OS confinement matches the path the kernel resolves. A root reached
    // through a symlink — on macOS every path under `/var`, which is a
    // symlink to `/private/var` — is granted under a spelling nothing the
    // child does ever produces, so every write into the person's own project
    // comes back "Operation not permitted". Canonicalising changes how the
    // root is SPELLED, never which directory it is, and a path that cannot be
    // canonicalised (it does not exist yet) keeps the spelling it came with.
    let project_root = config
        .project_root
        .canonicalize()
        .unwrap_or_else(|_| config.project_root.to_path_buf())
        .to_string_lossy()
        .into_owned();
    let linked_harn = burin_tui_util::product_info::linked_harn();
    let runtime_version = harn_vm::bytecode_cache::HARN_VERSION;
    if linked_harn.version.trim_start_matches('v') != runtime_version {
        return Err(anyhow!(
            "linked Harn provenance is stale: Burin records {} but the harn-vm compiled into this \
             binary is {}. The two disagree because the build resolved Harn from more than one \
             source, so run `pnpm run check:harn-source-census` to see which crates came from \
             where; it names the packages that did not move. Setting BURIN_HARN_SOURCE_ROOT alone \
             redirects only the declared independent leaves, so repin to the checkout's pushed \
             commit before execution.",
            linked_harn.version,
            runtime_version
        ));
    }
    let provenance = RuntimeContractProvenance {
        harn_version: runtime_version.to_string(),
        harn_revision: linked_harn.revision.to_string(),
        host_name: "burin-headless".to_string(),
        host_version: burin_tui_util::product_info::version().to_string(),
        host_revision: burin_tui_util::product_info::git_sha().to_string(),
        contracts_version: RUN_AUTHORITY_PLAN_SCHEMA.to_string(),
        runtime_digest: format!(
            "harn:{};burin:{}",
            linked_harn.revision,
            burin_tui_util::product_info::git_sha()
        ),
    };

    let capability_policy = run_capability_policy(config.engine, &project_root, config.provider_io);
    // Two facts, never one variable. `plan_budget` is what this run asks to
    // spend; `ceiling_budget` is what the host allows. Harn refuses the run when
    // the first exceeds the second, which is only possible while they are
    // resolved from different sources (bc#8537).
    let plan_budget = run_budget(config.engine.budget, config.time_budget);
    let ceiling_budget = run_budget(
        config.spend_ceiling.ceiling_for(config.engine.budget),
        config.time_ceiling,
    );
    let startup_deadline_at_ms = now_ms()
        .checked_add(config.time_budget.as_millis().min(u128::from(u64::MAX)) as u64)
        .ok_or_else(|| anyhow!("headless startup deadline overflow"))?;

    let mut network = Vec::new();
    let mut secrets = Vec::new();
    let mut admitted_environment: Vec<String> = host_runtime_environment_names();
    let mut sdk_credential_environment = Vec::new();
    let mut provider_names = BTreeSet::new();
    if config.provider_io {
        provider_names.insert(config.provider.to_string());
        provider_names.extend(config.additional_providers);
    }
    let launch = match launch_inputs {
        Some(launch) => launch,
        None => crate::PreparedEngineLaunch::capture_for_provider(
            config.engine,
            config.project_root,
            config.provider,
        )?,
    };
    let launcher = &launch.launcher;
    for provider_name in provider_names {
        let provider = provider_config(&provider_name).ok_or_else(|| {
            anyhow!("provider '{provider_name}' is absent from the linked Harn catalog")
        })?;
        let requirement = network_requirement(
            &provider_name,
            &session_environment_params::provider_base_url(&provider, launcher)?,
        )?;
        if !network.iter().any(|existing: &NetworkRequirement| {
            existing.destination == requirement.destination
                && existing.protocol == requirement.protocol
                && existing.port == requirement.port
        }) {
            network.push(requirement);
        }
        secrets.extend(
            auth_env_names(&provider.auth_env)
                .into_iter()
                .map(|name| provider_secret(&provider_name, &name))
                .collect::<Result<Vec<_>>>()?,
        );
        admitted_environment.extend(auth_env_names(&provider.auth_env));
        admitted_environment.extend(provider.credential_env.iter().cloned());
        sdk_credential_environment.extend(provider.credential_env);
        if let Some(name) = provider.base_url_env.as_ref() {
            admitted_environment.push(name.clone());
        }
    }
    // The session grants an operator's signing override; declaring it here
    // puts the same names in the intent and its authority requirements.
    admitted_environment.extend(git_signing::signing_override_names(launcher)?);

    // Cargo owns wrapper resolution, so Cargo is asked rather than imitated;
    // see `compiler_wrapper`. The intent declares the dependency when Cargo
    // could not run what it resolved, and the host facts never admit it, so
    // preparation blocks by name. The probe runs under `capability_policy`,
    // the ceiling this run will execute under, so a wrapper Cargo can reach
    // here but not there is refused now instead of killing the build later.
    // `Unmeasured` declares nothing: the probe learned nothing about the
    // wrapper, and inventing a refusal from that would block runs over an
    // absent cargo or an unrelated failure. It is not silent either — the
    // reason goes on the report below, so "this check cannot run here" is
    // readable rather than indistinguishable from "this check found nothing".
    //
    // What the child will NOT hold, from the owner of that rule rather than
    // from a second copy of it, so the probe measures the environment the run
    // gets instead of the one this process was launched with.
    let mut in_process_environment = in_process_environment(&secrets);
    in_process_environment.extend(sdk_credential_environment);
    in_process_environment.sort();
    in_process_environment.dedup();
    let declared_environment = declared_session_environment_with_launcher(
        &admitted_environment,
        &in_process_environment,
        launcher,
        None,
    )?;
    let withheld_environment = declared_environment.dropped;
    let probe_context = crate::build_probe_runtime::BuildProbeContext {
        environment: &declared_environment.child_environment,
        runtime: probe_runtime,
    };
    let compiler_probe_started = probe_runtime.started();
    let mut preflight = preflight_for_project(
        config.project_root,
        &capability_policy,
        &withheld_environment,
        &config.link_requirement,
        &probe_context,
    );
    let compiler_probe_elapsed = probe_runtime.elapsed(compiler_probe_started);
    // Asked only of runs that said they need an executable. The compile probe
    // above applies to Rust projects; linking is conditional, and running
    // it on every run would change that trade (#9079). A run that did not
    // declare the need keeps `NotRequired`, which the receipt reports as what
    // it is rather than as a pass.
    preflight.link = match &config.link_requirement {
        LinkRequirement::Required => crate::link_probe::probe_link(
            config.project_root,
            &capability_policy,
            crate::build_preflight_receipt::measured_output_directory(&preflight),
            &withheld_environment,
            &probe_context,
        ),
        LinkRequirement::NotRequired { reason } => LinkProbe::NotRequired {
            reason: reason.clone(),
        },
    };
    // A run that must produce an executable and cannot link one is refused
    // here, before any model call, for the same reason the output directory
    // is: it would otherwise die at the linker after the model work is
    // already paid for.
    //
    // The remedy is the run's ROOTS, never the build output directory. That
    // false remedy is exactly what bc#9061 removed, and putting it back would
    // send people to move a directory that was never the problem.
    if let LinkProbe::Unavailable { linker, outcome } = &preflight.link {
        return Err(anyhow!(
            "this run said it needs to build an executable, and it cannot reach \
             {linker} to link one. {linker} sits outside the roots this run was \
             given, so the build would fail at the link step, after the model \
             calls that led to it. The attempt ended with: {outcome}. Start the \
             run with a sandbox profile whose roots include {linker}."
        ));
    }
    // The output directory is refused HERE rather than declared as an unmet
    // requirement, because Harn's intent has no filesystem-root channel that
    // means "the run needs this and the host does not grant it": every root
    // in the intent is a root the run would EXECUTE with, so declaring one
    // asks for the widening instead of refusing it. The product decision is
    // to refuse, and this is the seam that already refuses a run that cannot
    // work — the linked-runtime mismatch above takes the same exit. Nothing
    // has been spent at this point: preparation has not reached the approval
    // batch, and no model has been called.
    if let OutputDirectoryProbe::Unwritable { directory, outcome } = &preflight.output_directory {
        return Err(anyhow!(
            "this project's Rust builds write to {directory}, and this run cannot write there, \
             so a build would fail part way through, after the model calls that led to it. The \
             attempt ended with: {outcome}. Point CARGO_TARGET_DIR or build.target-dir at a \
             directory inside the project, or start the run with a sandbox profile that grants \
             that directory."
        ));
    }
    // The probe decided; preparation records the decision and admits the
    // names, and NOTHING here writes to this process.
    //
    // Harn's value-free grants resolve against the run's captured launcher.
    // Project this decision there, never into the next run's process inputs.
    //
    // Admitting the names is the half that is easy to miss and is still
    // preparation's: the session environment is an allowlist, so a name nobody
    // admits is scrubbed at the boundary and the empty value never arrives.
    if preflight.compiler_cache.neutralises() {
        admitted_environment.extend(
            crate::compiler_wrapper::WRAPPER_DISABLE_ENV
                .iter()
                .map(|name| (*name).to_string()),
        );
    }
    // What the second probe found, so a refusal names both. `Used` and
    // `Neutralised` never reach a refusal, and saying so is better than an
    // empty string that reads as "nothing was tried".
    let neutralised_outcome = match &preflight.compiler_cache {
        CompilerCache::Refused {
            neutralised_outcome,
            ..
        } => neutralised_outcome.clone(),
        other => format!("the second probe was not reached ({other:?})"),
    };
    let wrapper_probes: Vec<_> = match &preflight.wrapper {
        WrapperProbe::Unusable { command, outcome } => {
            vec![compiler_wrapper_probe(
                command,
                outcome,
                config.project_root,
                &neutralised_outcome,
            )]
        }
        // The run is still refused, and the refusal says something more
        // useful than "your wrapper does not work". The probe established,
        // by flipping one typed policy field and nothing else, that this
        // wrapper runs when a confined child may open a TCP loopback socket
        // and does not when it may not. That is what a local compiler cache
        // needs in order to reach its own server.
        //
        // Refusing is the honest interim answer rather than the final one.
        // The run cannot proceed with this wrapper, and the session
        // vocabulary cannot yet state the empty value that would switch the
        // wrapper off for the child, so there is nothing to do but stop and
        // say why. When that vocabulary exists the answer becomes: disable
        // the wrapper for the child, announce it, and let the run compile
        // uncached.
        WrapperProbe::NeedsLoopback { command, outcome } => {
            vec![compiler_wrapper_loopback_probe(
                command,
                outcome,
                config.project_root,
                &neutralised_outcome,
            )]
        }
        WrapperProbe::Ready | WrapperProbe::Unmeasured { .. } => Vec::new(),
    };
    let available_wrapper_probes: Vec<ToolchainProbeRequirement> = Vec::new();

    let intent = RunIntent {
        intent_id: config.intent_id,
        verifier_loaders: Vec::new(),
        capability_policy: capability_policy.clone(),
        network: network.clone(),
        secrets: secrets.clone(),
        admitted_environment: admitted_environment.clone(),
        process_sockets: Vec::new(),
        mcp: Vec::new(),
        toolchain_probes: wrapper_probes.clone(),
        identity_brokers: Vec::new(),
        budget: plan_budget.clone(),
        provenance: provenance.clone(),
        interactivity: RunInteractivity::NonInteractive,
        startup_deadline_at_ms,
        receipt_uri: config.receipt_path.to_string_lossy().into_owned(),
    };
    let tool_approval_policy: ToolApprovalPolicy = serde_json::from_value(serde_json::json!({
        "allow_sensitive_paths": true,
        "allow_external_paths": true,
        "rules": [{
            "id": "burin-headless-prepared-run",
            "action": "ask",
            "match": {"tool": "prepared_run.*"},
            "reason": "review the complete headless authority envelope",
            "approval": {"risk": "prepared_run"}
        }]
    }))
    .expect("static prepared-run approval policy");
    let approval_availability = if config.approval_available {
        ApprovalAvailability::Available
    } else {
        ApprovalAvailability::Unavailable
    };
    let approval_policy = RunApprovalPolicy::construct(
        RunAuthorityPosture {
            interactivity: intent.interactivity,
            approval_availability,
            // The headless adapter receives an explicit project root and
            // materializes the run around it. Declare that host fact directly;
            // Harn owns whether project policy is usable and never needs to
            // infer trust from a path shape.
            workspace_trust: WorkspaceTrust::HostMaterialized,
        },
        |_| tool_approval_policy,
    );
    let net_policy = NetPolicy {
        allow: Arc::new(
            network
                .iter()
                .map(|network| {
                    NetPolicyRule::parse_host(&network.destination, Some(vec![network.port]))
                        .map_err(|error| anyhow!(error))
                })
                .collect::<Result<Vec<_>>>()?,
        ),
        deny: Arc::new(Vec::new()),
        default: NetPolicyDefault::Deny,
        on_violation: OnViolation::Error,
    };
    let host_facts = HostFacts {
        capability_ceiling: capability_policy,
        admitted_verifier_loaders: BTreeSet::new(),
        approval_policy,
        approved_batches: BTreeMap::new(),
        net_policy,
        secret_bindings: secrets.iter().cloned().collect(),
        secret_brokers: BTreeMap::from([(
            SecretSourceKind::ProcessLocal,
            SecretBrokerFacts {
                outside_sandbox: true,
                supports_non_interactive: true,
                may_prompt_gui: false,
                zeroizing_handles: true,
            },
        )]),
        admitted_environment: admitted_environment.into_iter().collect(),
        process_sockets: BTreeSet::new(),
        mcp: BTreeSet::new(),
        toolchain_probes: available_wrapper_probes.into_iter().collect(),
        identity_brokers: BTreeMap::new(),
        budget_ceiling: ceiling_budget,
        provenance,
    };
    let mut filesystem_read = vec![AuthorityRequirement::FilesystemRead {
        root: project_root.clone(),
    }];
    filesystem_read.extend(
        intent
            .capability_policy
            .read_only_roots
            .iter()
            .cloned()
            .map(|root| AuthorityRequirement::FilesystemRead { root }),
    );
    let filesystem_write = AuthorityRequirement::FilesystemWrite { root: project_root };
    let effective_sandbox_profile = intent
        .capability_policy
        .sandbox_profile
        .as_str()
        .to_string();
    // An explicitly unconfined run still names its profile here, under the
    // `none` preset, which is the same row Harn's own prepared run writes for
    // an empty preset set. Mapping the presets alone would drop the row
    // entirely, and an ABSENT process-authority census does not read as "no
    // presets were asked for" -- it reads as a census nobody wrote. The two
    // are the difference between a run that stated it wanted no confinement
    // and a run whose authority was never recorded.
    const NO_PRESETS: &str = "none";
    let presets = intent.capability_policy.process_sandbox.effective_presets();
    let presets: Vec<String> = if presets.is_empty() {
        vec![NO_PRESETS.to_string()]
    } else {
        presets
            .into_iter()
            .map(|preset| {
                serde_json::to_value(preset)
                    .expect("serialize process sandbox preset")
                    .as_str()
                    .expect("process sandbox preset is a string")
                    .to_string()
            })
            .collect()
    };
    let mut process = presets
        .into_iter()
        .map(|preset| AuthorityRequirement::ProcessSandbox {
            profile: effective_sandbox_profile.clone(),
            preset,
        })
        .collect::<Vec<_>>();
    process.extend(
        intent
            .capability_policy
            .process_sandbox
            .read_roots
            .iter()
            .cloned()
            .map(|root| AuthorityRequirement::ProcessReadRoot { root }),
    );
    process.extend(
        intent
            .capability_policy
            .process_sandbox
            .write_roots
            .iter()
            .cloned()
            .map(|root| AuthorityRequirement::ProcessWriteRoot { root }),
    );
    let environment = intent
        .admitted_environment
        .iter()
        .cloned()
        .map(|name| AuthorityRequirement::Environment { name })
        .collect();
    let launch = if preflight.compiler_cache.neutralises() {
        launch.neutralise_compiler_wrapper()
    } else {
        launch
    };
    Ok(PreparedHeadlessCodingRun {
        launch,
        neutralise_compiler_wrapper: preflight.compiler_cache.neutralises(),
        in_process_environment,
        intent,
        host_facts,
        build_preflight: crate::build_preflight_receipt::build_preflight_report(
            &preflight,
            compiler_probe_elapsed,
        ),
        filesystem_read,
        filesystem_write,
        process,
        environment,
        network: network
            .into_iter()
            .map(AuthorityRequirement::Network)
            .collect(),
        secrets: secrets
            .into_iter()
            .map(AuthorityRequirement::Secret)
            .collect(),
    })
}

/// Prepare the reviewed run.
///
/// Every requirement this run needs is in the reviewed plan before the lease is
/// issued. Nothing widens it afterwards: the read surface is the static
/// toolchain registry (`crate::sandbox`), so there is no post-readiness
/// discovery step and no lease delta to apply.
pub fn ready_prepared_run<E>(
    prepared: &PreparedRun<E>,
    intent: RunIntent,
    host_facts: HostFacts,
) -> Result<Box<AuthorityLease>> {
    ready_lease(prepared, intent, host_facts)
}

/// Prepare `intent`, answering the single reviewed batch when this host holds
/// an approval decider.
fn ready_lease<E>(
    prepared: &PreparedRun<E>,
    intent: RunIntent,
    mut host_facts: HostFacts,
) -> Result<Box<AuthorityLease>> {
    match prepared.prepare(intent.clone(), host_facts.clone()) {
        PreparationOutcome::NeedsApproval {
            batched_requests, ..
        } if host_facts.approval_policy.posture().approval_availability
            == ApprovalAvailability::Available =>
        {
            host_facts.approved_batches.insert(
                batched_requests.batch_fingerprint,
                ToolPermissionDecider::UserPolicy,
            );
            match prepared.prepare(intent, host_facts) {
                PreparationOutcome::Ready {
                    authority_lease, ..
                } => Ok(authority_lease),
                outcome => Err(preparation_error(outcome)),
            }
        }
        PreparationOutcome::Ready {
            authority_lease, ..
        } => Ok(authority_lease),
        outcome => Err(preparation_error(outcome)),
    }
}

/// A refused launch retains Harn's decision for structured surface projections.
#[derive(Debug)]
pub struct PreparedRunError(pub PreparationOutcome);

impl std::fmt::Display for PreparedRunError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match &self.0 {
            PreparationOutcome::NeedsApproval { .. } => {
                formatter.write_str("prepared run needs one unavailable authority decision")
            }
            PreparationOutcome::Blocked { diagnostics, .. } => {
                formatter.write_str("prepared run blocked before side effects")?;
                for diagnostic in diagnostics {
                    write!(formatter, "; {}: {}", diagnostic.code, diagnostic.message)?;
                }
                Ok(())
            }
            PreparationOutcome::Ready { .. } => {
                formatter.write_str("prepared run returned an unexpected second readiness outcome")
            }
        }
    }
}

impl std::error::Error for PreparedRunError {}

fn preparation_error(outcome: PreparationOutcome) -> anyhow::Error {
    PreparedRunError(outcome).into()
}

/// The declared spend dimension for a run the operator opted out of.
///
/// Harn's `RunBudget` has no way to say "no ceiling": every dimension is
/// `Option`, and `missing_dimensions` refuses preparation when one is `None`.
/// So an explicit opt-out needs a value, and this is the only value that cannot
/// be misread as a ceiling somebody chose. It is 18 quintillion dollars; no
/// plausible ceiling is within nine orders of magnitude of it.
///
/// The receipt does not rely on a reader noticing the magnitude.
/// `spend_ceiling_report` states the opt-out and names the setting that caused
/// it, and that record is what a reader is meant to consult.
///
/// The honest fix is an unbounded variant in Harn's contract, which is an
/// upstream change; when it lands this constant is what it replaces.
const OPTED_OUT_SPEND_MICROUSD: u64 = u64::MAX;

/// Project a resolved [`BudgetConfig`] into a `RunBudget`.
///
/// Called TWICE per run, with different inputs, and that is the point. The plan
/// gets this invocation's request; the host ceiling gets what the persisted
/// configuration allows. Passing one result to both fields is the bc#8537
/// defect: Harn's `plan.budget.exceeds(&host.budget_ceiling)` then compares a
/// value to itself and the up-front refusal is unreachable for every input.
///
/// Every field here is a READ-BACK of a ceiling that is actually in force, never
/// a literal. `spend_microusd` previously fell back to `1_000_000` whenever no
/// USD cap was configured, so a receipt reader concluded a one-dollar ceiling
/// bounded a run that had no ceiling at all (bc#8377). The enforced spec comes
/// from `BudgetConfig::into_budget_spec`, which returns `None` in that case, so
/// the literal was contradicted by the very policy it claimed to describe.
///
/// The two ways a ceiling can be absent are NOT alike, which is what bc#8376
/// settled. `agent.spendingLimits.enabled: false` is the operator saying they
/// want no ceiling, and that choice is honoured on every surface: the run
/// declares [`OPTED_OUT_SPEND_MICROUSD`] and proceeds. A configuration that
/// merely produced no number is not an opt-out and still has no business
/// running unbounded, so it keeps `None` and Harn still refuses it.
///
/// Before this, both cases produced `None` and the headless agent refused to
/// start at all for an operator who had turned the ceiling off, with a
/// diagnostic that named a missing budget declaration rather than their own
/// setting.
fn run_budget(budget: BudgetConfig, time_budget: Duration) -> RunBudget {
    RunBudget {
        spend_microusd: budget
            .max_cost_usd
            .map(|value| (value * 1_000_000.0).round() as u64)
            .or_else(|| budget.is_opted_out().then_some(OPTED_OUT_SPEND_MICROUSD)),
        time_ms: Some(time_budget.as_millis().min(u128::from(u64::MAX)) as u64),
        // NOT a read-back: Burin's Rust layer arms no turn ceiling. The real one
        // is the agent pipeline's `iteration_budget`, which lives in `.harn` and
        // is not resolvable at this preparation seam. Tracked separately; do not
        // read this field as evidence of an enforced turn ceiling.
        turns: Some(64),
    }
}

fn provider_secret(provider: &str, environment_name: &str) -> Result<SecretRequirement> {
    let normalized = environment_name
        .chars()
        .map(|character| {
            if character.is_ascii_alphanumeric() {
                character.to_ascii_lowercase()
            } else {
                '_'
            }
        })
        .collect::<String>();
    Ok(SecretRequirement {
        reference: SecretReference::parse(&format!(
            "harn-secret://burin.provider_auth/{normalized}"
        ))
        .map_err(|error| anyhow!(error))?,
        source: SecretSourceKind::ProcessLocal,
        consumer: SecretConsumerBinding {
            kind: SecretConsumerKind::Provider,
            id: provider.to_string(),
            environment_name: Some(environment_name.to_string()),
        },
    })
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u128::from(u64::MAX)) as u64
}

#[cfg(test)]
#[path = "run_authority_tests.rs"]
mod tests;
