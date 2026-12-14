//! Per-engine model helper admission and captured credential authority.

use std::fmt;
use std::io;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use harn_vm::security::SessionEnvironment;

/// The engine and its captured helpers share one shutdown owner.
pub(crate) struct OwnedEngineControl {
    pub(crate) handle: harn_serve::AcpChannelHandle,
    pub(crate) session_projection: Option<crate::SessionRunRecordProjection>,
    pub(crate) model_children: Option<ModelChildCapability>,
}

impl OwnedEngineControl {
    pub(crate) fn shutdown(&self) {
        if let Some(children) = &self.model_children {
            children.revoke();
        }
        self.handle.shutdown();
    }

    pub(crate) fn settle_model_children(&self, grace: Duration) -> anyhow::Result<()> {
        if let Some(children) = &self.model_children {
            children.revoke_and_settle(grace)?;
        }
        Ok(())
    }
}

/// An explicit host capability, never serialized into pipeline or ACP input.
#[derive(Clone)]
pub struct ModelChildCapability(Arc<Inner>);

struct Inner {
    project_root: std::path::PathBuf,
    runtime: Option<burin_tui_util::harn_driver::CapturedModelRuntime>,
    pub(crate) policy: SessionEnvironment,
    privacy_boundary: String,
    pub(crate) provider: Option<crate::provider_credentials::SessionProviderCredentials>,
    cancelled: AtomicBool,
    state: Mutex<State>,
    changed: Condvar,
}

#[derive(Default)]
struct State {
    revoked: bool,
    active: usize,
    unmeasured: bool,
}

impl fmt::Debug for ModelChildCapability {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        // The captured environment and credential provider are not diagnostics.
        formatter.write_str("ModelChildCapability(<captured authority>)")
    }
}

impl ModelChildCapability {
    pub(crate) fn capture(
        launch: &crate::PreparedEngineLaunch,
        session_environment: &Option<SessionEnvironment>,
    ) -> anyhow::Result<Self> {
        // Explicit Inherit is absent on ACP, but the helper retains the same
        // captured policy as an owned value.
        let policy = match session_environment {
            Some(policy) => policy.clone(),
            None => launch.launcher.launch(
                harn_vm::security::EnvironmentPolicyKind::Inherited,
                Vec::new(),
            )?,
        };
        Ok(Self::new(
            launch,
            policy,
            crate::inference_privacy::host_boundary_json()?,
        ))
    }

    pub(crate) fn new(
        launch: &crate::PreparedEngineLaunch,
        policy: SessionEnvironment,
        privacy_boundary: String,
    ) -> Self {
        let runtime = launch
            .launcher
            .launch(harn_vm::security::EnvironmentPolicyKind::Inherited, vec![])
            .and_then(|captured| harn_vm::security::resolve_env(&captured, &|_| None, &|_, _| None))
            .ok()
            .and_then(|environment| {
                burin_tui_util::harn_driver::CapturedModelRuntime::capture(
                    &launch.project_root.to_string_lossy(),
                    &environment,
                )
                .ok()
            });
        Self(Arc::new(Inner {
            project_root: launch.project_root.clone(),
            runtime,
            policy,
            privacy_boundary,
            provider: launch.provider_credentials.clone(),
            cancelled: AtomicBool::new(false),
            state: Mutex::new(State::default()),
            changed: Condvar::new(),
        }))
    }

    pub(crate) fn admit(&self) -> io::Result<Admission> {
        let mut state = self.0.state.lock().map_err(|_| unmeasured())?;
        if state.revoked || state.unmeasured || self.cancelled() {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "the model helper runtime has retired",
            ));
        }
        state.active = state.active.checked_add(1).ok_or_else(unmeasured)?;
        Ok(Admission {
            capability: self.clone(),
            settled: false,
        })
    }

    pub(crate) fn cancelled(&self) -> bool {
        self.0.cancelled.load(Ordering::Acquire)
    }

    pub(crate) fn revoke(&self) {
        // Poison is already unmeasured. Cancellation still reaches an existing
        // Harn wait even when bookkeeping cannot be inspected.
        self.0.cancelled.store(true, Ordering::Release);
        if let Ok(mut state) = self.0.state.lock() {
            state.revoked = true;
        }
        self.0.changed.notify_all();
    }

    pub(crate) fn revoke_and_settle(&self, grace: Duration) -> io::Result<()> {
        self.revoke();
        let deadline = Instant::now() + grace;
        let mut state = self.0.state.lock().map_err(|_| unmeasured())?;
        loop {
            if state.unmeasured {
                return Err(unmeasured());
            }
            if state.active == 0 {
                return Ok(());
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "model helper shutdown is still pending",
                ));
            }
            let (next, _) = self
                .0
                .changed
                .wait_timeout(state, remaining)
                .map_err(|_| unmeasured())?;
            state = next;
        }
    }

    pub(crate) fn policy(&self) -> &SessionEnvironment {
        &self.0.policy
    }

    /// The saved ceiling captured with the engine. An interactive engine's
    /// inherited policy does not hold it, and a helper without one is unbounded.
    pub(crate) fn privacy_boundary(&self) -> &str {
        &self.0.privacy_boundary
    }

    /// The same captured ceiling, as the engine's mandatory ACP host floor.
    pub(crate) fn inference_boundary(
        &self,
    ) -> anyhow::Result<harn_vm::llm::api::InferenceBoundary> {
        use anyhow::Context;
        serde_json::from_str(&self.0.privacy_boundary)
            .context("could not project inference privacy authority")
    }

    pub(crate) fn project_root(&self) -> &std::path::Path {
        &self.0.project_root
    }

    pub(crate) fn captured_runtime(
        &self,
    ) -> io::Result<&burin_tui_util::harn_driver::CapturedModelRuntime> {
        self.0.runtime.as_ref().ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::PermissionDenied,
                "the captured model helper runtime is unavailable",
            )
        })
    }

    pub(crate) fn provider(
        &self,
    ) -> Option<crate::provider_credentials::SessionProviderCredentials> {
        self.0.provider.clone()
    }
}

/// Reserve before preparing credentials. Retirement cannot miss a launch that
/// has begun preparation but has not spawned its process yet.
pub(crate) struct Admission {
    capability: ModelChildCapability,
    settled: bool,
}

impl Admission {
    pub(crate) fn settle(mut self) {
        self.settled = true;
    }
}

impl Drop for Admission {
    fn drop(&mut self) {
        if let Ok(mut state) = self.capability.0.state.lock() {
            // Leaving a scope or unwinding is not evidence of child settlement.
            state.unmeasured |= !self.settled;
            match state.active.checked_sub(1) {
                Some(active) => state.active = active,
                None => state.unmeasured = true,
            }
        }
        self.capability.0.changed.notify_all();
    }
}

fn unmeasured() -> io::Error {
    io::Error::other("model helper shutdown could not be confirmed")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn local_only_boundary() -> String {
        burin_tui_util::privacy_profile::PrivacyProfile::default().host_boundary_json()
    }

    fn capability() -> ModelChildCapability {
        let launcher = harn_vm::security::LauncherEnvironment::from_snapshot(
            std::collections::BTreeMap::from([(
                "OPENAI_API_KEY".into(),
                "synthetic-private".into(),
            )]),
        );
        let policy = launcher
            .launch(harn_vm::security::EnvironmentPolicyKind::Inherited, vec![])
            .unwrap();
        let launch = crate::PreparedEngineLaunch {
            project_root: "/synthetic/project".into(),
            launcher,
            provider_credentials: None,
            github_login: None,
        };
        ModelChildCapability::new(&launch, policy, local_only_boundary())
    }

    #[test]
    fn retirement_revokes_a_reservation_before_spawn() {
        let capability = capability();
        let admitted = capability.admit().unwrap();
        capability.revoke();
        assert!(capability.cancelled());
        assert!(capability.admit().is_err());
        assert_eq!(
            capability
                .revoke_and_settle(Duration::ZERO)
                .unwrap_err()
                .kind(),
            io::ErrorKind::TimedOut
        );
        admitted.settle();
        capability.revoke_and_settle(Duration::ZERO).unwrap();
    }

    #[test]
    fn unconfirmed_completion_is_not_shutdown_authority() {
        let capability = capability();
        drop(capability.admit().unwrap());
        assert!(capability.admit().is_err());
        assert!(capability.revoke_and_settle(Duration::ZERO).is_err());
    }

    #[test]
    fn separate_engines_do_not_share_revocation_or_credential_diagnostics() {
        let first = capability();
        let second = capability();
        first.revoke();
        assert!(first.admit().is_err());
        second.admit().unwrap().settle();
        assert!(!format!("{second:?}").contains("synthetic-private"));
        second.revoke_and_settle(Duration::ZERO).unwrap();
    }
}
