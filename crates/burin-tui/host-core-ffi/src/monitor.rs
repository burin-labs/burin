use std::{collections::BTreeMap, future::Future, path::Path, sync::Arc};

#[derive(Debug, uniffi::Error)]
pub enum MonitorError {
    Failed { reason: String },
}

impl std::fmt::Display for MonitorError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Failed { reason } => f.write_str(reason),
        }
    }
}
impl std::error::Error for MonitorError {}

fn failed(error: impl std::fmt::Display) -> MonitorError {
    MonitorError::Failed {
        reason: error.to_string(),
    }
}

#[derive(uniffi::Record)]
pub struct NativeMonitorBatch {
    pub id: String,
    pub batch_ids: Vec<String>,
    pub body: String,
}

#[derive(uniffi::Object)]
pub struct NativeMonitorSession {
    inner: burin_monitor::MonitorSession,
    runtime: tokio::runtime::Runtime,
}

#[uniffi::export]
pub fn monitor_wake_prompt() -> String {
    burin_monitor::MONITOR_TASK.trim().into()
}

impl NativeMonitorSession {
    fn run<T, E: std::fmt::Display>(
        &self,
        future: impl Future<Output = Result<T, E>>,
    ) -> Result<T, MonitorError> {
        self.runtime.block_on(future).map_err(failed)
    }
}

#[uniffi::export]
impl NativeMonitorSession {
    #[uniffi::constructor]
    pub fn new(
        project_root: String,
        state_root: Option<String>,
        inbox_dir: String,
        session_id: String,
        interval_seconds: u32,
    ) -> Result<Arc<Self>, MonitorError> {
        let mut environment = BTreeMap::new();
        if let Some(state) = state_root {
            environment.insert("HARN_STATE_DIR".into(), state);
        }
        let launcher = harn_vm::security::LauncherEnvironment::from_snapshot(environment);
        let scope = harn_vm::SessionStoreScope::resolve(Path::new(&project_root), &launcher)
            .map_err(failed)?;
        Ok(Arc::new(Self {
            inner: burin_monitor::MonitorSession::new(
                scope,
                session_id,
                interval_seconds,
                Some(inbox_dir.into()),
            )
            .map_err(failed)?,
            runtime: tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(failed)?,
        }))
    }

    pub fn poll(
        &self,
        sent: Vec<String>,
        recover: bool,
    ) -> Result<Option<NativeMonitorBatch>, MonitorError> {
        let pending = self.run(self.inner.poll(&sent, recover))?;
        Ok(pending.map(|batch| NativeMonitorBatch {
            id: batch["id"].as_str().expect("journal batch id").into(),
            batch_ids: batch["batch_ids"]
                .as_array()
                .expect("journal batch ids")
                .iter()
                .map(|id| id.as_str().expect("journal batch id").into())
                .collect(),
            body: burin_monitor::batch_reminder(&batch)["body"]
                .as_str()
                .expect("reminder body")
                .into(),
        }))
    }

    pub fn complete(&self, batch_id: String) -> Result<(), MonitorError> {
        self.run(self.inner.complete(&batch_id))
    }

    pub fn reserve_wake(&self, now_ms: u64) -> Result<u64, MonitorError> {
        self.run(self.inner.reserve_wake(now_ms))
    }
}
