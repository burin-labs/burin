//! Captured executable and runtime choices for the engine's model helpers.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, Result};

use super::HarnBinary;

pub struct CapturedModelRuntime {
    pub(super) binary: HarnBinary,
    pub(super) pipeline_root: PathBuf,
    pub(super) state_dir: PathBuf,
    pub(super) replay_path: Option<PathBuf>,
}

impl CapturedModelRuntime {
    /// Resolve once through the existing owners, over the engine's captured
    /// launcher rather than whatever environment a later helper thread sees.
    pub fn capture(project_root: &str, environment: &BTreeMap<String, String>) -> Result<Self> {
        if !Path::new(project_root).is_absolute() {
            return Err(anyhow!("captured model helper project must be absolute"));
        }
        let lookup = |name: &str| environment.get(name).map(std::ffi::OsString::from);
        let binary =
            super::binary::find_pipeline_harn_binary_with_environment(project_root, &lookup)?;
        if !binary.receives_provider_credentials() {
            return Err(anyhow!(
                "the selected project executable cannot receive model credentials"
            ));
        }
        let pipeline_root = crate::paths::resolve_pipelines_root_with_environment(
            Some(Path::new(project_root)),
            &lookup,
        )
        .ok_or_else(|| anyhow!("captured model helper pipelines are unavailable"))?
        .root;
        let state_dir = crate::paths::prepare_harn_state_dir_with_override(
            project_root,
            lookup("HARN_STATE_DIR"),
        );
        // Relative operator locators retain the ordinary launcher's semantics,
        // but cannot be retained for a helper that runs after cwd changes.
        if !binary.path().is_absolute() || !pipeline_root.is_absolute() || !state_dir.is_absolute()
        {
            return Err(anyhow!("captured model helper locators must be absolute"));
        }
        let replay_path = environment
            .get(super::LLM_MOCK_REPLAY_PATH_ENV)
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .map(|path| {
                if path.is_absolute() {
                    path
                } else {
                    Path::new(project_root).join(path)
                }
            });
        Ok(Self {
            binary,
            pipeline_root,
            state_dir,
            replay_path,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retained_runtime_refuses_a_relative_state_locator() {
        let project = tempfile::tempdir().unwrap();
        let executable = project.path().join("operator-harn");
        std::fs::write(&executable, "never executed").unwrap();
        let mut environment = BTreeMap::from([
            (
                "BURIN_HARN_BINARY".into(),
                executable.to_string_lossy().into_owned(),
            ),
            (
                "HARN_STATE_DIR".into(),
                project.path().join("state").to_string_lossy().into_owned(),
            ),
        ]);
        assert!(
            CapturedModelRuntime::capture(project.path().to_str().unwrap(), &environment).is_ok()
        );
        environment.insert("HARN_STATE_DIR".into(), "later-cwd-state".into());
        assert!(
            CapturedModelRuntime::capture(project.path().to_str().unwrap(), &environment).is_err()
        );
    }
}
