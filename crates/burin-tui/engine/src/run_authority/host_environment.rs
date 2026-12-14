//! Exact product settings a granted agent session may read.

/// One variable a headless run declares, and why.
///
/// The reason is not decoration. This table is a security boundary: every name
/// on it is a variable the agent's tool subprocesses will be able to read, so
/// a row that cannot say what breaks without it does not belong here.
pub(super) struct HostRuntimeEnvironmentVar {
    pub(super) name: &'static str,
    pub(super) reason: &'static str,
    pub(super) consumer: EnvironmentConsumer,
}

/// Who actually reads a declared name.
///
/// The table serves two different readers and they fail differently. A
/// pipeline read goes through `harness.env`, which consults the session
/// policy today, so an undeclared name there returns nil with no diagnostic
/// and the run continues on a wrong default. A tool subprocess reads its own
/// environment, which the policy bounds only once the runtime consults it at
/// the spawn seam.
///
/// Recording which reader needs a row is what lets the enumeration test check
/// both directions: a pipeline row that no pipeline reads is stale, and a
/// non-pipeline row that a pipeline does read is mislabelled.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum EnvironmentConsumer {
    /// A bundled pipeline reads it through `harness.env`.
    Pipeline,
    /// A tool subprocess or the runtime itself reads it; no pipeline does.
    RuntimeOrChild,
}

/// The host wiring a headless agent run needs, beyond Harn's own allowlist.
///
/// Harn's `ENV_ALLOWLIST` covers POSIX and toolchain essentials. It knows
/// nothing about how Burin points the runtime at a provider registry, a model
/// catalog, or a pipeline tree, because those are product facts. Every one of
/// them is a path or a mode, never a credential; provider credentials reach a
/// run through the catalog's own `auth_env` names, appended separately below,
/// so that this table never needs a secret on it.
///
/// Add a row when an isolated run fails for want of a variable, and say what
/// failed. Never widen this to a pattern or a prefix: the whole point of
/// bc#8690 is that the child stops receiving names nobody enumerated.
pub(super) const HOST_RUNTIME_ENVIRONMENT: &[HostRuntimeEnvironmentVar] = &[
    HostRuntimeEnvironmentVar {
        name: "PATH",
        reason: "the child resolves every program it runs through it",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "GIT_AUTHOR_NAME",
        reason: "repository commit checks need the author identity selected by the launcher",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "GIT_AUTHOR_EMAIL",
        reason: "repository commit checks need the author identity selected by the launcher",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "COREPACK_HOME",
        reason: "Corepack resolves the installed pnpm version here; without it a confined \
                 verifier attempts an unavailable registry download",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "GEM_HOME",
        reason: "workspace provisioning installs Ruby dependencies here; omitting it makes \
                 bundle exec report installed test runners missing",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "GEM_SPEC_CACHE",
        reason: "the selected Ruby package metadata cache belongs to the provisioned workspace",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BUNDLE_PATH",
        reason: "the repository setup contract selects the installed bundle location",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BUNDLE_USER_HOME",
        reason: "Bundler must read the same workspace configuration used during provisioning",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "MIX_HOME",
        reason: "workspace provisioning installs Hex under this Mix home; omitting it makes \
                 an offline Elixir command try to download Hex again",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "HEX_HOME",
        reason: "the Elixir package cache must match the one populated before the agent starts",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_PIPELINE_DIR",
        reason: "the host selects its pipeline tree before supplying typed pipelines_root",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_PIPELINE",
        reason: "the host's explicit single-pipeline selector",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "WINDIR",
        reason: "how the environment scan tells Windows apart; Windows itself sets it, \
                 and without this row the scan reads nil and calls the host unknown",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_HARNESS",
        reason: "the harness identity this run reports itself under",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_PROJECT_ROOT",
        reason: "the workspace root Harn anchors capability path scope to",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_STATE_DIR",
        reason: "where Harn writes session state, transcripts, and run records",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_CACHE_DIR",
        reason: "Harn's bytecode and resource cache; unset, every run recompiles",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_DEFAULT_SHELL",
        reason: "the explicit shell selected for confined command tools",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_HOST_PROVIDERS_CONFIG",
        reason: "the provider registry Burin hands the runtime; without it the \
                 run's own model is an unknown provider",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_PROVIDERS_CONFIG",
        reason: "the operator-level provider registry, the sibling of the host one",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_LLM_PROVIDER",
        reason: "the selected provider, read in-process when routing a call",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_LLM_MODEL",
        reason: "the selected model, read in-process when routing a call",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_PROVIDER_CATALOG",
        reason: "the model catalog this run resolves routing and limits from",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_PROVIDER_CATALOG_PATH",
        reason: "the higher-precedence spelling of the model catalog override",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_HOME",
        reason: "the product state root; a run pointed elsewhere must stay there",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_TUI_CONFIG_DIR",
        reason: "the resolved settings directory for this run",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_CREDENTIAL_STORE_PATH",
        reason: "the durable credential store location, a path and not a secret",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_SKIP_KEYCHAIN",
        reason: "the hermetic-run posture; a run that loses it may prompt the OS keychain",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_CACHE_DISABLE",
        reason: "the pipeline must honor an explicit cache bypass so independent eval trials \
                 cannot reuse earlier model answers",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_QC_MODEL",
        reason: "Harn's quality model resolver must use the declared model override",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_LLM_MOCK_PATH",
        reason: "the replay fixture a deterministic run reads its model answers from",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_COMMAND_STEERING_MODE",
        reason: "the command-policy choice the steering gate reads at the precheck seam",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_FLAGS_FILE",
        reason: "the feature-flag cache the native host resolves before assembling pipeline input",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_FLAGS_LOCAL_FILE",
        reason: "the per-run flag overlay; without it an armed flag reads as unset",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_AGENT_SURFACE",
        reason: "which surface the run speaks as, which changes the loop's shape",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_PIPELINE_INPUT_JSON",
        reason: "the typed input envelope a non-agent pipeline is handed",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_HARN_ENRICH_CONCURRENCY",
        reason: "the parallel-work limit for enrichment and librarian refresh",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_ENRICH_BATCH_SIZE",
        reason: "the number of context items in each enrichment batch",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_SEARCH_PROVIDER",
        reason: "which search backend the run's tools use",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_WEB_FETCH_EXTRACTOR",
        reason: "which extractor turns a fetched page into text",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_WEB_FETCH_RAW",
        reason: "whether a fetch returns raw bytes instead of extracted text",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_WEB_FETCH_SUMMARY_MAX_CHARS",
        reason: "the ceiling on a fetch summary",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_SUMMARIZER_MODEL",
        reason: "the model used for summarization, distinct from the main model",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_SUMMARIZER_PROVIDER",
        reason: "the provider that serves that summarizer",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_COMPUTER_USE",
        reason: "whether desktop-control tools are offered at all",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_SMART_ESCALATION",
        reason: "whether the loop may escalate a difficult step",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_CHURN_GROUNDED_MIN_SCORE",
        reason: "the grounding floor below which churn is refused",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_CHURN_GROUNDED_MAX_DIRS",
        reason: "the maximum number of directories refreshed for churn grounding",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_CHURN_GROUNDED_MAX_ANCHOR_FILES",
        reason: "the maximum number of source files read per grounded directory",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_CHURN_GROUNDED_MAX_OUTPUT_TOKENS",
        reason: "the output budget for each churn-grounding model call",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_CHURN_GROUNDED_TIMEOUT_SECONDS",
        reason: "the deadline for each churn-grounding model call",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_ENV",
        reason: "the deployment context for the host's feature-flag refresher",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_EVAL_EGRESS_POLICY",
        reason: "the egress policy an eval cell runs under",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_EVAL_MODEL",
        reason: "the evaluator's fallback model when no evaluator override is set",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_EVAL_MODEL_EVALUATOR",
        reason: "the evaluator model selected separately from the task model",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_EVAL_PROVIDER_EVALUATOR",
        reason: "the provider selected for the evaluator model",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_EVAL_RESOLVE_TARGET",
        reason: "the target an eval cell resolves against",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_HARN_REPO_ROOT",
        reason: "the Harn checkout a Harn-authoring run reads from",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BURIN_REJECT_PROBE_TARGET",
        reason: "the target the authoritative-reject probe aims at",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_TASK",
        reason: "the task text when the runtime rather than the host supplies it",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "LOCAL_LLM_BASE_URL",
        reason: "the endpoint a local model server is reached at",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "LOCAL_LLM_MODEL",
        reason: "which local model that server should serve",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "BENCH_MODEL",
        reason: "the model a benchmark pipeline pins",
        consumer: EnvironmentConsumer::Pipeline,
    },
    HostRuntimeEnvironmentVar {
        name: "HARN_EGRESS_BLOCK_PRIVATE",
        reason: "the egress posture the eval boundary sets; losing it would loosen the run",
        consumer: EnvironmentConsumer::RuntimeOrChild,
    },
];

/// Which reader the host runtime table records for `name`, if it declares it.
///
/// On the envelope this separates two different failures that print the same
/// way. A pipeline reader that is absent means the run took a default without
/// saying so, because a pipeline's environment read answers nil for a name the
/// policy does not grant. A runtime-or-child reader that is absent means a
/// tool subprocess will be missing it instead.
pub(super) fn host_runtime_consumer(name: &str) -> Option<EnvironmentConsumer> {
    HOST_RUNTIME_ENVIRONMENT
        .iter()
        .find(|row| row.name == name)
        .map(|row| row.consumer)
}

/// The names the host runtime declares, for a caller that needs the same
/// starting census `prepared_headless_coding_run` builds. Provider secrets are
/// not here: they are resolved per run and never affect Cargo.
pub(crate) fn host_runtime_environment_names() -> Vec<String> {
    HOST_RUNTIME_ENVIRONMENT
        .iter()
        .map(|row| row.name.to_string())
        .collect()
}

/// What the host runtime table says breaks without `name`, if it declares it.
pub(super) fn host_runtime_reason(name: &str) -> Option<&'static str> {
    HOST_RUNTIME_ENVIRONMENT
        .iter()
        .find(|row| row.name == name)
        .map(|row| row.reason)
}
