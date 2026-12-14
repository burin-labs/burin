use std::sync::{Arc, Mutex};
use std::time::Instant;

use harn_hostlib::code_index::{CodeIndexCapability, SessionWarmOutcome};
use serde::Serialize;

#[derive(Clone, Debug, Serialize)]
pub struct WorkspaceIndexPreparation {
    pub owner: &'static str,
    pub foreground_completed: bool,
    pub foreground_elapsed_ms: u128,
    pub background_in_flight: bool,
    pub session_warm_outcome: Option<&'static str>,
    pub session_warm_requested: Option<bool>,
}

/// Observations of the index actually installed in this runtime's VM.
#[derive(Clone, Default)]
pub(crate) struct StartupObservation(Arc<Mutex<Option<IndexPreparation>>>);

struct IndexPreparation {
    index: CodeIndexCapability,
    started: Instant,
    foreground_ms: Option<u128>,
    outcome: Option<SessionWarmOutcome>,
}

impl StartupObservation {
    pub(crate) fn begin_index(&self, index: CodeIndexCapability) {
        *self.0.lock().unwrap_or_else(|error| error.into_inner()) = Some(IndexPreparation {
            index,
            started: Instant::now(),
            foreground_ms: None,
            outcome: None,
        });
    }

    pub(crate) fn finish_index(&self, outcome: Option<SessionWarmOutcome>) {
        if let Some(index) = self
            .0
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .as_mut()
        {
            index.foreground_ms = Some(index.started.elapsed().as_millis());
            index.outcome = outcome;
        }
    }

    pub(crate) fn report(&self) -> Option<WorkspaceIndexPreparation> {
        let guard = self.0.lock().unwrap_or_else(|error| error.into_inner());
        let index = guard.as_ref()?;
        Some(WorkspaceIndexPreparation {
            owner: "harn_hostlib.code_index",
            foreground_completed: index.foreground_ms.is_some(),
            foreground_elapsed_ms: index
                .foreground_ms
                .unwrap_or_else(|| index.started.elapsed().as_millis()),
            background_in_flight: !index.index.is_idle(),
            session_warm_outcome: index.outcome.map(|outcome| match outcome {
                SessionWarmOutcome::AlreadyLive => "already_live",
                SessionWarmOutcome::Building => "building",
                SessionWarmOutcome::SpawnFailed => "spawn_failed",
            }),
            session_warm_requested: index.foreground_ms.map(|_| index.outcome.is_some()),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_observation_binds_to_the_installed_index_and_never_turns_absence_into_success() {
        let observer = StartupObservation::default();
        assert!(observer.report().is_none());
        let root = tempfile::tempdir().unwrap();
        std::fs::write(root.path().join("example.rs"), "fn main() {}\n").unwrap();
        let index = CodeIndexCapability::default();
        observer.begin_index(index.clone());
        let pending = observer.report().unwrap();
        assert!(!pending.foreground_completed);
        assert!(pending.session_warm_requested.is_none());
        let outcome = index.warm_session(root.path());
        observer.finish_index(Some(outcome));
        index.wait_until_idle();
        let observed = observer.report().unwrap();
        assert!(observed.foreground_completed);
        assert!(!observed.background_in_flight);
        assert_eq!(observed.session_warm_requested, Some(true));
        assert_eq!(observed.session_warm_outcome, Some("building"));
        observer.finish_index(Some(SessionWarmOutcome::SpawnFailed));
        assert_eq!(
            observer.report().unwrap().session_warm_outcome,
            Some("spawn_failed")
        );
    }
}
