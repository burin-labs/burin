//! An accepted signal after authority admission must prevent the VM prompt.
use super::*;
use std::sync::atomic::AtomicUsize;

struct AcceptedSignalExecutor {
    signals: Mutex<Option<OperatorSignals>>,
    prompt_calls: Arc<AtomicUsize>,
}

#[async_trait::async_trait]
impl PreparedRunExecutor for AcceptedSignalExecutor {
    type Output = AgentTurn;
    type Error = anyhow::Error;

    async fn execute(&self, authority: &AuthorityUse) -> Result<AgentTurn> {
        let signals = self.signals.lock().unwrap().take().expect("one execution");
        execute_prepared_agent_turn(authority, signals, |_| {
            self.prompt_calls.fetch_add(1, Ordering::SeqCst);
            Ok(AgentTurn {
                completed: true,
                ..AgentTurn::default()
            })
        })
    }
}

#[test]
fn accepted_pre_prompt_signal_persists_stopped_without_invoking_the_prompt() {
    use burin_tui_engine::{LinkNotRequiredReason, LinkRequirement};
    use burin_tui_util::agent_config::{SpendCeilingSource, SpendDimensions};

    for (signal, reason) in [
        (Some("SIGINT"), Some("interrupted_sigint")),
        (Some("SIGTERM"), Some("interrupted_sigterm")),
        (None, None),
    ] {
        let project = tempfile::tempdir().expect("isolated project");
        let receipt_path = project.path().join("authority.ndjson");
        let contract = {
            let profile = burin_tui_util::test_env::EnvGuard::new(&["BURIN_HOME"]);
            profile.set("BURIN_HOME", project.path());
            let mut engine = EngineConfig::default()
                .non_interactive()
                .without_provider_credentials();
            engine.budget = BudgetConfig {
                max_cost_usd: Some(1.0),
                max_tokens: None,
                source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
            };
            prepared_headless_coding_run(HeadlessPreparedRunConfig {
                intent_id: "headless-pre-prompt-stop".into(),
                project_root: project.path(),
                provider: "openai",
                additional_providers: Vec::new(),
                receipt_path: receipt_path.clone(),
                engine: &engine,
                time_budget: Duration::from_secs(30),
                spend_ceiling: engine.budget,
                time_ceiling: Duration::from_secs(60),
                provider_io: false,
                approval_available: true,
                cancellation: None,
                link_requirement: LinkRequirement::NotRequired {
                    reason: LinkNotRequiredReason::NoVerifier,
                },
            })
            .expect("real headless authority contract")
        };
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let calls = Arc::new(AtomicUsize::new(0));
        let (signals, sender) = OperatorSignals::inbox_for_test(&runtime);
        let cancellation = signals.cancellation();
        let run = PreparedRun::new(
            AcceptedSignalExecutor {
                signals: Mutex::new(Some(signals)),
                prompt_calls: calls.clone(),
            },
            Arc::new(NdjsonAuthorityReceiptSink::new(&receipt_path)),
        );
        let lease =
            ready_prepared_run(&run, contract.intent, contract.host_facts).expect("admitted lease");
        // Match the real watcher ordering, but only after admission: this is
        // the race the outer preparation check cannot consume.
        if let Some(signal) = signal {
            sender.send(signal).expect("accepted operator signal");
            cancellation.store(true, Ordering::Release);
        }
        let (turn, receipt) = match runtime.block_on(run.execute(lease)) {
            ExecutionOutcome::Completed { output, receipt } => (output, receipt),
            _ => panic!("executor must return its observed outcome"),
        };
        assert!(receipt.executor_invoked);
        assert_eq!(calls.load(Ordering::SeqCst), usize::from(signal.is_none()));
        assert!(turn.tool_call_events.is_empty());
        assert!(turn.host_requests.is_empty());
        let receipt_wire = serde_json::to_value(&receipt).unwrap();
        if let Some(reason) = reason {
            assert!(!turn.completed);
            assert_eq!(turn.incomplete_reason.as_deref(), Some(reason));
            let terminal = turn
                .terminal_outcome
                .as_ref()
                .expect("accepted signal's typed terminal");
            assert_eq!(terminal["kind"], "user_cancelled");
            assert_eq!(terminal["reason"], reason);
            assert_eq!(terminal["owner"], "user");
            assert_eq!(receipt_wire["stage"], "stopped");
            assert_eq!(receipt_wire["status"], "stopped");
            let observed = receipt
                .agent_terminal
                .as_ref()
                .expect("authority stop identity");
            assert_eq!(observed.reason, reason);
            assert_eq!(observed.owner, "user");
        } else {
            assert!(turn.completed);
            assert!(turn.terminal_outcome.is_none());
            assert!(receipt.agent_terminal.is_none());
            assert_eq!(receipt_wire["status"], "completed");
        }
        let persisted = std::fs::read_to_string(&receipt_path).unwrap();
        let terminal_receipts: Vec<Value> = persisted
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .filter(|receipt: &Value| {
                matches!(receipt["stage"].as_str(), Some("terminal" | "stopped"))
            })
            .collect();
        assert_eq!(terminal_receipts, vec![receipt_wire]);
    }
}
