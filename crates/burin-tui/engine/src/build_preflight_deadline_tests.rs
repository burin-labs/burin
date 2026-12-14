//! Preparation records timed-out probes as unmeasured, using per-run inputs.
//! Native process-tree cleanup is owned and exercised by Harn's process tests.

use std::collections::BTreeMap;
use std::os::unix::process::ExitStatusExt;
use std::process::{Command, Output};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use burin_tui_util::agent_config::{SpendCeilingSource, SpendDimensions};
use harn_hostlib::process::{
    MockProcessConfig, MockSpawner, ProcessError, ProcessSpawner, SpawnSpec,
};
use harn_vm::clock::PausedClock;

use crate::build_probe_runtime::{
    BuildProbeRuntime, CargoProbeError, CargoProbeRunner, BUILD_PROBE_TIMEOUT,
};
use crate::link_probe::{LinkNotRequiredReason, LinkRequirement};
use crate::run_authority::{prepared_headless_coding_run_with_inputs, HeadlessPreparedRunConfig};
use crate::{BudgetConfig, EngineConfig, PreparedEngineLaunch};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Stall {
    Compiler,
    Linker,
    Spawn,
}

struct RecordedCargo {
    project: std::path::PathBuf,
    clock: Arc<PausedClock>,
    stall: Stall,
    calls: Mutex<Vec<String>>,
}

impl CargoProbeRunner for RecordedCargo {
    fn run(&self, command: Command, timeout: Duration) -> Result<Output, CargoProbeError> {
        assert_eq!(
            timeout, BUILD_PROBE_TIMEOUT,
            "the production deadline reaches the runner"
        );
        assert_eq!(command.get_current_dir(), Some(self.project.as_path()));
        let environment: BTreeMap<_, _> = command
            .get_envs()
            .filter_map(|(key, value)| {
                value.map(|value| {
                    (
                        key.to_string_lossy().into_owned(),
                        value.to_string_lossy().into_owned(),
                    )
                })
            })
            .collect();
        assert_eq!(
            environment.get("CARGO_HOME"),
            Some(&self.project.join("cargo-home").display().to_string())
        );
        assert_eq!(
            environment.get("PATH").map(String::as_str),
            Some("/recorded-toolchain/bin")
        );
        let step = command
            .get_args()
            .next()
            .unwrap()
            .to_str()
            .unwrap()
            .to_string();
        self.calls.lock().unwrap().push(step.clone());
        let stdout = match step.as_str() {
            "locate-project" => self
                .project
                .join("Cargo.toml")
                .display()
                .to_string()
                .into_bytes(),
            "metadata" => serde_json::to_vec(
                &serde_json::json!({"target_directory": self.project.join("target")}),
            )
            .unwrap(),
            "build" if self.stall == Stall::Compiler => {
                self.clock.advance(BUILD_PROBE_TIMEOUT);
                return Err(CargoProbeError::TimedOut);
            }
            "build" => Vec::new(),
            other => panic!("unexpected compiler probe step: {other}"),
        };
        Ok(Output {
            status: std::process::ExitStatus::from_raw(0),
            stdout,
            stderr: Vec::new(),
        })
    }
}

struct RecordedLink {
    clock: Arc<PausedClock>,
    spawner: Arc<MockSpawner>,
}

impl ProcessSpawner for RecordedLink {
    fn spawn(
        &self,
        spec: SpawnSpec,
    ) -> Result<Box<dyn harn_hostlib::process::ProcessHandle>, ProcessError> {
        assert_eq!(spec.program, "cargo");
        assert_eq!(spec.args.first().map(String::as_str), Some("build"));
        self.clock.advance(BUILD_PROBE_TIMEOUT);
        self.spawner.spawn(spec)
    }
}

fn prepare_probe(stall: Stall) -> serde_json::Value {
    // Sibling environment tests mutate TMPDIR while these cases run freely.
    let project = tempfile::tempdir_in("/tmp").expect("project");
    let root = project.path().canonicalize().unwrap();
    std::fs::write(root.join("Cargo.toml"), "[workspace]\n").unwrap();
    let clock = PausedClock::new(time::OffsetDateTime::UNIX_EPOCH);
    let cargo = Arc::new(RecordedCargo {
        project: root.clone(),
        clock: clock.clone(),
        stall,
        calls: Mutex::new(Vec::new()),
    });
    let spawner = Arc::new(MockSpawner::new());
    let child =
        if stall == Stall::Compiler {
            None
        } else {
            Some(spawner.enqueue(MockProcessConfig {
                force_timeout: stall == Stall::Linker,
                spawn_error:
                    (stall == Stall::Spawn).then(|| {
                        ProcessError::Spawn("recorded compiler-wrapper deadline".to_string())
                    }),
                ..MockProcessConfig::default()
            }))
        };
    let runtime = BuildProbeRuntime {
        clock: clock.clone(),
        cargo: cargo.clone(),
        spawner: Arc::new(RecordedLink {
            clock,
            spawner: spawner.clone(),
        }),
    };
    let mut engine = EngineConfig::default().non_interactive();
    engine.sandbox.profile = crate::sandbox::SandboxProfileChoice::Unrestricted;
    engine.budget = BudgetConfig {
        max_cost_usd: Some(5.0),
        max_tokens: None,
        source: SpendCeilingSource::UserConfig(SpendDimensions::Cost),
    };
    let launcher = harn_vm::security::LauncherEnvironment::from_snapshot(BTreeMap::from([
        (
            "CARGO_HOME".to_string(),
            root.join("cargo-home").display().to_string(),
        ),
        ("PATH".to_string(), "/recorded-toolchain/bin".to_string()),
    ]));
    let launch = PreparedEngineLaunch::from_launcher(&engine, &root, launcher).unwrap();
    let prepared = prepared_headless_coding_run_with_inputs(
        HeadlessPreparedRunConfig {
            intent_id: "preflight-deadline".to_string(),
            project_root: &root,
            provider: "openai",
            additional_providers: Vec::new(),
            receipt_path: root.join("authority.ndjson"),
            engine: &engine,
            time_budget: Duration::from_secs(120),
            spend_ceiling: engine.budget,
            time_ceiling: Duration::from_secs(120),
            provider_io: false,
            approval_available: false,
            cancellation: None,
            link_requirement: if stall == Stall::Compiler {
                LinkRequirement::NotRequired {
                    reason: LinkNotRequiredReason::DeclaredFalse,
                }
            } else {
                LinkRequirement::Required
            },
        },
        Some(launch),
        &runtime,
    )
    .expect("a timeout records uncertainty rather than refusing preparation");
    assert_eq!(
        *cargo.calls.lock().unwrap(),
        ["locate-project", "metadata", "build"]
    );
    assert_eq!(
        spawner.captured().len(),
        usize::from(stall != Stall::Compiler)
    );
    if stall == Stall::Linker {
        assert!(
            child.unwrap().was_killed(),
            "the timed-out handle must be stopped"
        );
    }
    assert_eq!(
        prepared.build_preflight["compiler_probe_ms"],
        if stall == Stall::Compiler { 30_000 } else { 0 }
    );
    prepared.build_preflight
}

#[test]
fn a_compiler_timeout_records_unmeasured_without_refusing_preparation() {
    let report = prepare_probe(Stall::Compiler);
    assert_eq!(
        report["compiler_wrapper"]["state"], "unmeasured",
        "{report}"
    );
    assert_eq!(
        report["compiler_wrapper"]["reason"],
        "compiler probe cargo build exceeded its 30s deadline after 30000ms"
    );
}

#[test]
fn a_linker_timeout_records_unmeasured_without_refusing_preparation() {
    let report = prepare_probe(Stall::Linker);
    assert_eq!(report["compiler_wrapper"]["state"], "ready", "{report}");
    assert_eq!(report["link"]["state"], "unmeasured", "{report}");
    assert_eq!(
        report["link"]["reason"],
        "the link probe exceeded its 30s deadline after 30000ms"
    );
}

#[test]
fn a_stalled_process_seam_wrapper_probe_has_a_deadline() {
    let report = prepare_probe(Stall::Spawn);
    assert_eq!(report["compiler_wrapper"]["state"], "ready", "{report}");
    assert_eq!(report["link"]["state"], "unmeasured", "{report}");
    assert_eq!(
        report["link"]["reason"],
        "the link probe exceeded its 30s deadline after 30000ms"
    );
}
