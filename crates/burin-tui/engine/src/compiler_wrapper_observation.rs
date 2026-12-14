use std::sync::{Arc, Mutex};

use harn_vm::process_sandbox::rustc_wrapper::RustcWrapperApplication;
use harn_vm::run_events::{RunEvent, RunEventKind, RunEventSink};
use serde::Serialize;

const MAX_RECORDED_APPLICATIONS: usize = 256;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CompilerWrapperObservationState {
    Incomplete,
    NotObserved,
    Observed,
}

#[derive(Clone, Debug, Serialize)]
pub struct CompilerWrapperApplications {
    pub schema: &'static str,
    pub evidence: &'static str,
    pub state: CompilerWrapperObservationState,
    pub capture_finished: bool,
    pub observed_count: u64,
    pub invalid_count: u64,
    pub omitted_count: u64,
    pub applications: Vec<CompilerWrapperApplicationCount>,
}

#[derive(Clone, Debug, Serialize)]
pub struct CompilerWrapperApplicationCount {
    pub application: RustcWrapperApplication,
    pub count: u64,
}

#[derive(Default)]
struct Applications {
    finished: bool,
    observed: u64,
    invalid: u64,
    omitted: u64,
    records: Vec<CompilerWrapperApplicationCount>,
}

#[derive(Clone, Default)]
pub(crate) struct CompilerWrapperObservation(Arc<Mutex<Applications>>);

impl CompilerWrapperObservation {
    pub(crate) fn finish(&self) {
        self.0
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .finished = true;
    }

    pub(crate) fn record(&self, payload: serde_json::Value) {
        let mut observed = self.0.lock().unwrap_or_else(|error| error.into_inner());
        observed.finished = false;
        observed.observed = observed.observed.saturating_add(1);
        let Ok(application) = RustcWrapperApplication::decode(payload) else {
            observed.invalid = observed.invalid.saturating_add(1);
            return;
        };
        if let Some(record) = observed
            .records
            .iter_mut()
            .find(|record| record.application == application)
        {
            record.count = record.count.saturating_add(1);
        } else if observed.records.len() < MAX_RECORDED_APPLICATIONS {
            observed.records.push(CompilerWrapperApplicationCount {
                application,
                count: 1,
            });
        } else {
            observed.omitted = observed.omitted.saturating_add(1);
        }
    }

    pub(crate) fn report(&self) -> CompilerWrapperApplications {
        let observed = self.0.lock().unwrap_or_else(|error| error.into_inner());
        CompilerWrapperApplications {
            schema: "burin.compiler_wrapper_applications.v1",
            evidence: "command_preparation",
            state: if !observed.finished || observed.invalid > 0 || observed.omitted > 0 {
                CompilerWrapperObservationState::Incomplete
            } else if observed.observed == 0 {
                CompilerWrapperObservationState::NotObserved
            } else {
                CompilerWrapperObservationState::Observed
            },
            capture_finished: observed.finished,
            observed_count: observed.observed,
            invalid_count: observed.invalid,
            omitted_count: observed.omitted,
            applications: observed.records.clone(),
        }
    }
}

impl RunEventSink for CompilerWrapperObservation {
    fn enabled(&self, kind: RunEventKind) -> bool {
        kind == RunEventKind::CompilerWrapperApplied
    }

    fn emit(&self, event: RunEvent) {
        if let RunEvent::CompilerWrapperApplied { payload } = event {
            self.record(payload);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn application(wrapper: &str) -> serde_json::Value {
        serde_json::json!({
            "program": "cargo",
            "sandbox_profile": "os_hardened",
            "decision": {
                "disposition": "kept",
                "wrapper": wrapper,
                "cwd": "/workspace",
                "reason": "the confined compiler probe succeeded"
            }
        })
    }

    #[test]
    fn absent_invalid_and_known_applications_have_distinct_receipts() {
        let observer = CompilerWrapperObservation::default();
        assert_eq!(
            observer.report().state,
            CompilerWrapperObservationState::Incomplete
        );
        observer.finish();
        assert_eq!(
            observer.report().state,
            CompilerWrapperObservationState::NotObserved
        );
        observer.record(application("/workspace/wrapper"));
        observer.record(application("/workspace/wrapper"));
        assert!(!observer.report().capture_finished);
        assert_eq!(
            observer.report().state,
            CompilerWrapperObservationState::Incomplete
        );
        observer.finish();
        let measured = observer.report();
        assert_eq!(measured.state, CompilerWrapperObservationState::Observed);
        assert_eq!(measured.evidence, "command_preparation");
        assert_eq!(measured.observed_count, 2);
        assert_eq!(measured.applications.len(), 1);
        assert_eq!(measured.applications[0].count, 2);
        assert_eq!(
            measured.applications[0]
                .application
                .decision
                .wrapper
                .as_deref(),
            Some("/workspace/wrapper")
        );
        observer.record(serde_json::json!({"decision": "[REDACTED]"}));
        observer.finish();
        let invalid = observer.report();
        assert_eq!(invalid.state, CompilerWrapperObservationState::Incomplete);
        assert_eq!(invalid.observed_count, 3);
        assert_eq!(invalid.invalid_count, 1);
        assert_eq!(invalid.applications[0].count, 2);
    }

    #[test]
    fn bounded_records_preserve_omissions_and_existing_counts() {
        let observer = CompilerWrapperObservation::default();
        for index in 0..=MAX_RECORDED_APPLICATIONS {
            observer.record(application(&format!("/workspace/wrapper-{index}")));
        }
        observer.record(application("/workspace/wrapper-0"));
        observer.finish();
        let report = observer.report();
        assert_eq!(report.state, CompilerWrapperObservationState::Incomplete);
        assert_eq!(report.observed_count, MAX_RECORDED_APPLICATIONS as u64 + 2);
        assert_eq!(report.applications.len(), MAX_RECORDED_APPLICATIONS);
        assert_eq!(report.omitted_count, 1);
        assert_eq!(report.applications[0].count, 2);
    }
}
