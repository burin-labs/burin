//! Run-record projection bound to the same captured store as the engine.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, Context, Result};

/// Storage ownership is independent of the execution/capability project root.
#[derive(Clone, Debug)]
pub struct SessionRunRecordProjection {
    scope: harn_vm::SessionStoreScope,
    inbox_dir: PathBuf,
}

#[cfg(test)]
#[path = "session_projection_tests.rs"]
mod tests;

/// Bind saved-session readers and report requests to Harn's selected store.
pub fn install_process_session_store_backend() {
    burin_tui_util::session_catalog::install_session_store_backend(
        burin_tui_util::session_catalog::SessionStoreBackend {
            database_path: |workspace| {
                let launcher = harn_vm::security::LauncherEnvironment::capture();
                harn_vm::SessionStoreScope::resolve(workspace, &launcher)
                    .ok()
                    .map(|scope| scope.state_root().join("session-store.sqlite"))
            },
            project_run_record: |workspace, session_id| {
                let launcher = harn_vm::security::LauncherEnvironment::capture();
                let scope = harn_vm::SessionStoreScope::resolve(workspace, &launcher)?;
                // Synchronous consumers include commands running on the UI's
                // Tokio thread. The projector owns a runtime, so isolate it.
                std::thread::scope(|threads| {
                    threads
                        .spawn(|| SessionRunRecordProjection::project_in_scope(&scope, session_id))
                        .join()
                        .map_err(|_| std::io::Error::other("session report worker panicked"))?
                        .map_err(std::io::Error::other)
                })
            },
        },
    );
}

impl SessionRunRecordProjection {
    /// This local host may poll only the store captured by its owned runtime.
    pub fn monitor_session(
        &self,
        session_id: &str,
        interval_seconds: u32,
    ) -> Result<crate::signal_dispatch::MonitorSession> {
        crate::signal_dispatch::MonitorSession::new(
            self.scope.clone(),
            session_id.into(),
            interval_seconds,
            Some(self.inbox_dir.clone()),
        )
    }

    pub(crate) fn capture(launch: &crate::PreparedEngineLaunch) -> Result<Self> {
        let captured = launch.launcher.launch(
            harn_vm::security::EnvironmentPolicyKind::Inherited,
            Vec::new(),
        )?;
        let read = |name| harn_vm::security::lookup_env(&captured, name, &|_| None, &|_, _| None);
        let inbox_dir = match read("HARN_EXT_SIGNALS_DIR")?.filter(|dir| !dir.is_empty()) {
            Some(dir) => PathBuf::from(dir),
            None => read("HOME")?
                .map(PathBuf::from)
                .or_else(std::env::home_dir)
                .context("resolve captured monitor inbox home")?
                .join(".harn/signals"),
        };
        Ok(Self {
            scope: harn_vm::SessionStoreScope::resolve(&launch.project_root, &launch.launcher)
                .context("resolve engine session store for run-record projection")?,
            inbox_dir,
        })
    }

    /// The selected workspace and physical store captured by the engine.
    pub fn workspace(&self) -> &Path {
        self.scope.workspace()
    }

    pub fn database_path(&self) -> PathBuf {
        self.scope.state_root().join("session-store.sqlite")
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn for_test(workspace: &Path, state_root: &Path) -> Result<Self> {
        let launcher = harn_vm::security::LauncherEnvironment::from_snapshot(
            std::collections::BTreeMap::from([(
                "HARN_STATE_DIR".to_string(),
                state_root.to_string_lossy().into_owned(),
            )]),
        );
        Ok(Self {
            scope: harn_vm::SessionStoreScope::resolve(workspace, &launcher)?,
            inbox_dir: state_root.join("signals"),
        })
    }

    /// Project only a row belonging to the captured selected workspace.
    pub fn project(&self, session_id: &str) -> Result<Option<PathBuf>> {
        Self::project_in_scope(&self.scope, session_id)
    }

    fn project_in_scope(
        scope: &harn_vm::SessionStoreScope,
        session_id: &str,
    ) -> Result<Option<PathBuf>> {
        let database = scope.state_root().join("session-store.sqlite");
        let Some(session) = burin_tui_util::session_catalog::describe_project_session_at_store(
            &database,
            scope.workspace(),
            session_id,
        )?
        else {
            return Ok(None);
        };
        if session.message_count == Some(0) {
            // An unused selected-store seed is not a completed run. Reuse the
            // interactive seed owner, which rechecks before deleting it.
            if burin_tui_util::conversation_store::close_unused_interactive_session_at_store(
                &database,
                scope.workspace(),
                session_id,
            )? {
                return Ok(None);
            }
        }
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .context("build scoped Harn run-record projection runtime")?;
        let written = runtime
            .block_on(
                scope.run(harn_vm::orchestration::materialize_session_run_record(
                    scope.workspace(),
                    session_id,
                    None,
                )),
            )
            .map_err(|error| anyhow!(error.to_string()))?;
        let written = PathBuf::from(written);
        // The catalog admitted this exact row before any link mutation. It
        // retains its redactor and change-notification hooks at the same address.
        burin_tui_util::session_catalog::link_project_run_record_at_store(
            &database,
            scope.workspace(),
            session_id,
            &written,
        )?;
        Ok(Some(written))
    }
}
