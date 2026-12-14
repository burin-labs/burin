use super::*;

pub(super) fn combine_shutdown_result(
    turn: Result<AgentTurn>,
    shutdown: Result<()>,
) -> Result<AgentTurn> {
    match (turn, shutdown) {
        (Ok(turn), Ok(())) => Ok(turn),
        (Ok(_), Err(error)) => Err(error),
        (Err(error), Ok(())) => Err(error),
        (Err(error), Err(shutdown_error)) => Err(error.context(format!(
            "also failed to shutdown in-process ACP engine: {shutdown_error}"
        ))),
    }
}

pub(super) fn execute_prepared_agent_turn(
    authority: &AuthorityUse,
    mut signals: OperatorSignals,
    run: impl FnOnce(OperatorSignals) -> Result<AgentTurn>,
) -> Result<AgentTurn> {
    let result = if let Some(terminal) = signals.preparation_stop() {
        Ok(AgentTurn {
            incomplete_reason: Some(terminal.reason.clone()),
            terminal_outcome: Some(terminal.to_json()),
            ..AgentTurn::default()
        })
    } else {
        run(signals)
    };
    let turn = match &result {
        Ok(turn) => Some(turn),
        Err(error) => error
            .downcast_ref::<PromptResponseError>()
            .and_then(|error| error.partial_turn.as_deref()),
    };
    if let Some(terminal) = turn.and_then(|turn| turn.terminal_outcome.as_ref()) {
        authority.record_agent_terminal(
            serde_json::from_value(terminal.clone()).context("decode producer agent terminal")?,
        );
    }
    result
}

/// Runtime facts the Harn pipeline reads from `runtime.pipeline_input`.
#[derive(Clone)]
pub struct AgentTurnRuntime<'a> {
    pub session_inputs: Option<PathBuf>,
    /// Budget already validated at the command boundary, before provider or
    /// workspace preparation. The driver installs this exact typed value.
    pub budget: BudgetConfig,
    pub provider: &'a str,
    pub model: &'a str,
    pub tool_format: Option<&'a str>,
    pub model_context_window: Option<i64>,
    pub dry_run: bool,
    pub llm_mock: burin_tui_engine::llm_mock::Mode,
    pub workspace_mode: WorkspaceMode,
    /// False only for the assistant's private workspace.
    pub project_tools_enabled: bool,
    pub pipeline_input_overlay: Map<String, Value>,
    /// Session approval mode, folded into the `approval_policy` the host
    /// projects each turn (bc#6486). Separate from `permission_policy`, which
    /// only decides how an already-raised `session/request_permission` is
    /// answered.
    pub approval_mode: ApprovalMode,
    /// Who answers a call that `approval_mode`'s rule set sent to `ask`.
    ///
    /// Orthogonal to `approval_mode` and to `permission_policy`. On this
    /// surface `Host` means nobody can answer, which is why an `ask` here is
    /// `approval_unavailable` rather than a grant; `AutoReview` hands the same
    /// question to a reviewer instead.
    pub approval_resolver: ApprovalResolver,
    /// Invocation-scoped workspace acknowledgement. This is typed separately
    /// from approval mode and never persisted to the user's trust ledger.
    pub explicit_workspace_trust: Option<TrustLevel>,
    /// Declared mid-run user control events (stop / steer), placed
    /// deterministically by settled tool-call count.
    ///
    /// Empty for an ordinary run, which then takes the exact path it took
    /// before control events existed. See [`crate::control_events`] for why the
    /// trigger is a tool-call count and not a wall clock.
    pub control_events: ControlPlan,
    /// Whether the run-authority envelope may be approved for this run.
    ///
    /// A separate question from `permission_policy`, and it has to stay
    /// separate (bc#6524). Run authority asks once, up front, whether the
    /// operator authorized the prepared run at all; the permission policy
    /// answers a per-tool `ask` that the *user's rules* raised. Deriving one
    /// from the other made a fail-closed tool answer refuse the whole run
    /// before a single tool call, which is why `--approve prompt` never
    /// reached the permission layer at all.
    pub approval_available: bool,
    /// Requested confinement profile (`--sandbox-profile`). `None` falls back
    /// to `~/.burin/config.json`, then to this run's `agent_mode` default in
    /// `spec/sandbox-profile-mapping.toml`, then the confined product default.
    pub sandbox_profile: Option<String>,
    /// Invocation-scoped external read roots, admitted before run preparation.
    pub read_roots: Vec<String>,
    /// The `--mode` word this run was started with, `""` when none was named.
    ///
    /// Carried typed rather than dug out of `pipeline_input_overlay` because
    /// the sandbox resolver reads it before the overlay is anything the engine
    /// interprets, and a mode that owns a confinement default must not depend
    /// on a key another layer happens to project.
    pub agent_mode: &'a str,
    /// How Burin's two additional command gates behave (`--command-policy`).
    /// `None` takes the default, which steers rather than refuses.
    pub command_policy: Option<String>,
    /// Where to bind this run's control socket (`--control-socket`), so another
    /// process can stop, steer, or read the status of the live turn.
    ///
    /// `None` for an ordinary run, which then takes the exact path it took
    /// before the socket existed. Bound inside the driver runtime because the
    /// accept loop is spawned onto it; a relocation retry rebinds the same
    /// path, and the previous attempt's handle unlinks on drop.
    pub control_socket: Option<ControlSocketSpec>,
}

impl AgentTurnRuntime<'_> {
    /// Whether standard input closing stops this run (`--exit-with-controller`).
    pub(crate) fn controller_lifeline(&self) -> bool {
        self.control_socket
            .as_ref()
            .is_some_and(|spec| spec.controller_lifeline)
    }
}

/// Where a run's control socket binds, and the broker its forwarded approval
/// asks wait in. One value, so a run cannot forward asks without a socket for
/// the controller to answer on.
#[derive(Clone, Debug)]
pub struct ControlSocketSpec {
    pub path: PathBuf,
    pub asks: std::sync::Arc<crate::control_asks::AskBroker>,
    /// `--exit-with-controller`: standard input closing stops the run.
    pub controller_lifeline: bool,
}
