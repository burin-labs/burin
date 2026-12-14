//! The eval capability tier and the code-index warm-up it gates.
//!
//! Split out of the former 2563-line `engine/src/lib.rs`.

use super::*;

/// Reproducible-eval capability tier, selected by the `BURIN_EVAL_CAPABILITY_TIER`
/// env var. The tier is a "floor above the bug": a deterministic warm-up the
/// engine applies before any agent turn, so a measurement isolates harness
/// behavior from cold-start stalls.
///
/// The env-var name is the contract with the script-side `run-eval`
/// `--capability-tier` flag (a separate change), which sets this var and folds
/// it into the harness fingerprint. The engine side only READS it.
///
/// - `t0` (default, and the value for any unset/unknown env) does not run the
///   deterministic sync warm. Product sessions still get the non-blocking
///   [`warm_session_code_index`] unless opted out.
/// - `t1` / `t2` pre-warm the code index synchronously at the configurator seam.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum CapabilityTier {
    /// No deterministic sync warm. Product sessions still use session warm.
    #[default]
    T0,
    /// Deterministic code-index pre-warm.
    T1,
    /// Deterministic code-index pre-warm (room for richer warms later; today
    /// identical to T1 so the env value is forward-compatible).
    T2,
}

/// The env var that selects the capability tier. Contract with the script-side
/// `run-eval --capability-tier` flag.
pub const BURIN_EVAL_CAPABILITY_TIER_ENV: &str = "BURIN_EVAL_CAPABILITY_TIER";

/// Opt out of the default non-blocking session code-index warm.
///
/// Set to `0` / `false` / `off` / `no` to keep the shared index cold at
/// configure time (eval T0 cold-start measurements). Unset or any other value
/// leaves the product default on.
pub const BURIN_CODE_INDEX_SESSION_WARM_ENV: &str = "BURIN_CODE_INDEX_SESSION_WARM";

impl CapabilityTier {
    /// Resolve the tier from `BURIN_EVAL_CAPABILITY_TIER`. Unset, empty, or any
    /// unrecognized value resolves to `T0` (the no-op default), so a missing or
    /// malformed env never changes behavior. Case-insensitive.
    pub fn from_env() -> Self {
        std::env::var(BURIN_EVAL_CAPABILITY_TIER_ENV)
            .ok()
            .map(|raw| Self::parse(&raw))
            .unwrap_or_default()
    }

    /// Parse a tier token. Unknown tokens fall back to `T0` so the warm is
    /// strictly opt-in.
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "t1" => Self::T1,
            "t2" => Self::T2,
            _ => Self::T0,
        }
    }

    /// Whether this tier should pre-warm the code index synchronously.
    fn warms_code_index(self) -> bool {
        matches!(self, Self::T1 | Self::T2)
    }
}

fn session_code_index_warm_enabled() -> bool {
    match std::env::var(BURIN_CODE_INDEX_SESSION_WARM_ENV) {
        Ok(raw) => !matches!(
            raw.trim().to_ascii_lowercase().as_str(),
            "0" | "false" | "off" | "no"
        ),
        Err(_) => true,
    }
}

/// Non-blocking product warm: restore a snapshot when present, otherwise kick a
/// single-flight background rebuild into the shared hostlib index.
///
/// This is the durable root fix for cold identifier/word/trigram search.
/// While the background build is still running, readers keep
/// the #4416 text-fallback + typed degradation fact. Sync `ensure_initialised`
/// joins the same Harn single-flight gate instead of starting a second walk.
///
/// Opt out with `BURIN_CODE_INDEX_SESSION_WARM=0` for eval cold-start lanes.
pub(crate) fn warm_session_code_index(
    code_index: &harn_hostlib::code_index::CodeIndexCapability,
    project_root: &Path,
) -> Option<harn_hostlib::code_index::SessionWarmOutcome> {
    if !session_code_index_warm_enabled() {
        tracing::debug!(
            target: "burin_tui_engine::capability_tier",
            "session code-index warm disabled via {}",
            BURIN_CODE_INDEX_SESSION_WARM_ENV,
        );
        return None;
    }

    let root = canonical_project_root(project_root.to_path_buf());
    let outcome = code_index.warm_session(&root);
    tracing::debug!(
        target: "burin_tui_engine::capability_tier",
        ?outcome,
        root = %root.display(),
        "session code-index warm kicked",
    );
    Some(outcome)
}

/// The execution-policy frames this warm stepped aside from, and the way back.
///
/// # Why this is not `clear_execution_policy_stacks`
///
/// That call empties four things: the capability-policy stack, the approval-
/// policy stack, every operator approval grant, and the trusted-bridge call
/// depth. Only the first has a public reader, and it reads one frame. So a
/// clear-and-restore around this warm could only ever put back the top
/// capability policy, and it silently discarded the rest: a two-frame ceiling
/// came back as one frame, and the run's approval policy and the operator's
/// grants did not come back at all. A latency optimization must not be able to
/// widen what the rest of the session is allowed to do.
///
/// This takes only what the warm actually needs out of the way — the
/// capability-policy frames — one at a time, and puts them all back in the
/// order they were pushed. The approval policy, the grants, and the bridge
/// depth are never touched, because the warm never needed them cleared.
struct SuspendedExecutionPolicies {
    /// Outermost first, so restoring is a forward walk.
    frames: Vec<harn_vm::orchestration::CapabilityPolicy>,
}

impl SuspendedExecutionPolicies {
    fn take() -> Self {
        let mut frames = Vec::new();
        while let Some(policy) = harn_vm::orchestration::current_execution_policy() {
            frames.push(policy);
            harn_vm::orchestration::pop_execution_policy();
        }
        frames.reverse();
        Self { frames }
    }

    fn restore(self) {
        for policy in self.frames {
            harn_vm::orchestration::push_execution_policy(policy);
        }
    }
}

/// Deterministically pre-warm the workspace code index when the capability tier
/// asks for it. T0 is a no-op for this sync path.
///
/// This reuses the EXISTING `harn-hostlib` code-index indexer via the typed
/// `harness.code_index.rebuild` surface (the same indexer
/// `lib/host/codeindex.harn::host_codeindex_ensure_initialised` and the agent's
/// `bootstrap.harn` use on first turn). The rebuild populates the shared
/// `Arc<Mutex<IndexState>>` captured by the code-index capability closures;
/// because `Vm::baseline()` / `instantiate()` clone those closures by `Arc`,
/// the warm performed on this configurator VM is visible to the agent's
/// execution VM. No parallel indexer, no agent loop, no model.
///
/// The warm runs on the configurator VM via the typed
/// `harness.code_index.rebuild` surface. Under Harn ≥0.10.58 the free
/// `hostlib_code_index_*` bridge builtins are no longer registered for direct
/// call — session probes and configurator warms must use `harness.code_index.*`.
///
/// Determinism: the index content is a pure function of the frozen fixture
/// tree, and `rebuild`'s only agent-visible product is file/symbol facts (no
/// timestamps leak into agent-visible tool-result payloads), so two warms over
/// the same tree are byte-identical. Errors are swallowed: a warm is a latency
/// optimization, never a correctness gate — the agent's own bootstrap rebuild
/// still runs and remains the source of truth.
pub(crate) async fn warm_code_index(
    vm: &mut harn_vm::Vm,
    tier: CapabilityTier,
    project_root: &Path,
) {
    if !tier.warms_code_index() {
        return;
    }

    // Use the same explicit root the ACP session advertises through
    // `workspace.project_root`, not the process cwd that launched Burin.
    let root = canonical_project_root(project_root.to_path_buf());

    // Tiny pipeline: rebuild over the resolved root through the typed Harness
    // capability (the only admissible code-index surface under v0.10.58+).
    // Path is JSON-encoded so any separators/quotes are escaped safely.
    let root_literal = serde_json::Value::String(root.to_string_lossy().into_owned()).to_string();
    let warm_source = format!(
        "pipeline default(harness: Harness) {{\n  return harness.code_index.rebuild({{root: {root_literal}}})\n}}\n"
    );

    let chunk = match harn_vm::compile_source(&warm_source) {
        Ok(chunk) => chunk,
        Err(error) => {
            tracing::debug!(
                target: "burin_tui_engine::capability_tier",
                %error,
                "capability-tier code-index warm failed to compile; skipping (agent bootstrap still rebuilds)",
            );
            return;
        }
    };

    // Rebuild mutates code-index state. An ambient session effect ceiling on
    // this thread (left by ACP bring-up or a prior test) rejects `state:mutate`
    // — the warm is intentionally a pre-ceiling configurator step, so the
    // effect ceilings step aside for the duration and come back afterwards.
    let suspended = SuspendedExecutionPolicies::take();
    let execute_result = vm.execute(&chunk).await;
    suspended.restore();

    match execute_result {
        Ok(_) => tracing::debug!(
            target: "burin_tui_engine::capability_tier",
            tier = ?tier,
            root = %root.display(),
            "capability-tier code-index warm complete",
        ),
        Err(error) => tracing::debug!(
            target: "burin_tui_engine::capability_tier",
            %error,
            "capability-tier code-index warm failed at runtime; skipping (agent bootstrap still rebuilds)",
        ),
    }
}

#[cfg(test)]
mod suspended_execution_policy_tests {
    use super::SuspendedExecutionPolicies;
    use harn_vm::orchestration::{
        current_execution_policy, pop_execution_policy, push_execution_policy, CapabilityPolicy,
        SandboxProfile,
    };

    fn frame(profile: SandboxProfile, root: &str) -> CapabilityPolicy {
        CapabilityPolicy {
            sandbox_profile: profile,
            workspace_roots: vec![root.to_string()],
            ..CapabilityPolicy::default()
        }
    }

    fn drain() -> Vec<CapabilityPolicy> {
        let mut seen = Vec::new();
        while let Some(policy) = current_execution_policy() {
            seen.push(policy);
            pop_execution_policy();
        }
        seen
    }

    /// A ceiling deeper than one frame must come back whole.
    ///
    /// The seam this covers used to read the stack with a call that returns the
    /// top frame and empty it with a call that drops every frame, so a nested
    /// ceiling was silently flattened to its innermost entry for the rest of
    /// the session. Two frames rather than one is the whole point: a
    /// single-frame case passes either way and proves nothing.
    #[test]
    fn a_nested_ceiling_comes_back_with_every_frame_in_order() {
        let _ = drain();
        let outer = frame(SandboxProfile::Unrestricted, "/outer");
        let inner = frame(SandboxProfile::Worktree, "/inner");
        push_execution_policy(outer.clone());
        push_execution_policy(inner.clone());

        let suspended = SuspendedExecutionPolicies::take();
        assert!(
            current_execution_policy().is_none(),
            "the warm must actually run with the ceiling stepped aside, or this \
             measures nothing"
        );
        suspended.restore();

        let restored = drain();
        assert_eq!(
            restored,
            vec![inner, outer],
            "both frames must return, innermost on top"
        );
    }

    /// The empty case must not push a frame that was never there.
    #[test]
    fn nothing_suspended_restores_nothing() {
        let _ = drain();
        let suspended = SuspendedExecutionPolicies::take();
        suspended.restore();
        assert!(current_execution_policy().is_none());
    }
}
