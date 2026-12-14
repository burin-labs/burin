//! First-class startup workspace selection for project and assistant sessions.
//!
//! The selection is projected to pipelines as one typed record,
//! `workspace: {mode, projectToolsEnabled, root, consentedRoots}`. The host
//! fills `consentedRoots` for the assistant at each session bring-up with
//! [`project_consented_roots`]. `spec/workspace-record-vectors.json`
//! pins that shape for both this writer and the Harn reader
//! (`lib/host/runtime.harn` `host_workspace`).

use std::path::{Path, PathBuf};

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Map, Value};

const ASSISTANT_WORKSPACE_ENV: &str = "BURIN_ASSISTANT_WORKSPACE";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum WorkspaceMode {
    /// The coding agent over one project folder.
    Project,
    /// The one assistant: it coordinates parallel workers, remembers what the
    /// user tells it, and reaches connected services. It works over a project
    /// folder when one is selected, else over a private workspace with project
    /// tools off.
    Assistant,
}

impl WorkspaceMode {
    /// The pipeline entry. Both run the same turn; the assistant's entry also
    /// loads the connected-service tools, which a project session never compiles.
    pub const fn pipeline_entry(self) -> &'static str {
        match self {
            Self::Project => "mode/auto.harn",
            Self::Assistant => "mode/assistant.harn",
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Project => "project",
            Self::Assistant => "assistant",
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct WorkspaceSelection {
    pub mode: WorkspaceMode,
    pub root: PathBuf,
    /// Whether the root is a project the agent may read, edit, and run in.
    /// False only for the assistant's private workspace.
    pub project_tools_enabled: bool,
}

impl WorkspaceSelection {
    /// Resolve an interactive project workspace. An explicit CLI path wins
    /// over the `HARN_PROJECT_ROOT`/current-directory fallback and is
    /// normalized once at the workspace boundary.
    pub fn resolve_project(explicit_root: Option<&Path>) -> Result<Self> {
        let root = match explicit_root {
            Some(root) => validated_project_dir(root)?,
            None => project_root(),
        };
        Ok(Self {
            mode: WorkspaceMode::Project,
            root,
            project_tools_enabled: true,
        })
    }

    /// Resolve the assistant's workspace.
    ///
    /// A project folder is used when the user names one: an explicit path,
    /// else `HARN_PROJECT_ROOT`, else the current directory when it is inside
    /// a git repository. With none of those the assistant opens its private
    /// workspace with project tools off, so `burin --assistant` from a home
    /// directory never treats that directory as a codebase.
    pub fn resolve_assistant(explicit_root: Option<&Path>) -> Result<Self> {
        let project = match explicit_root {
            Some(root) => Some(validated_project_dir(root)?),
            None => env_project_root().or_else(|| {
                std::env::current_dir()
                    .ok()
                    .filter(|dir| crate::git_checkpoint::is_git_worktree(dir))
            }),
        };
        Self::assistant_over(project)
    }

    fn assistant_over(project: Option<PathBuf>) -> Result<Self> {
        if let Some(root) = project {
            return Ok(Self {
                mode: WorkspaceMode::Assistant,
                root,
                project_tools_enabled: true,
            });
        }
        let root = private_assistant_root()?;
        prepare_private_workspace(&root)?;
        Ok(Self {
            mode: WorkspaceMode::Assistant,
            root,
            project_tools_enabled: false,
        })
    }

    pub fn pipeline_input_overlay(&self) -> Map<String, Value> {
        let mut overlay = Map::new();
        overlay.insert(
            "workspace".to_string(),
            json!({
                "mode": self.mode.as_str(),
                "projectToolsEnabled": self.project_tools_enabled,
                "root": self.root.to_string_lossy(),
                "consentedRoots": [],
            }),
        );
        overlay
    }

    /// The startup arguments that reopen this workspace, before `--continue`.
    pub fn resume_arguments(&self) -> Vec<String> {
        let root = self.root.to_string_lossy().into_owned();
        match (self.mode, self.project_tools_enabled) {
            (WorkspaceMode::Project, _) => vec![root],
            (WorkspaceMode::Assistant, true) => vec!["--assistant".to_string(), root],
            (WorkspaceMode::Assistant, false) => vec!["--assistant".to_string()],
        }
    }
}

/// Name the consented folders the session mounted on a workspace record.
///
/// They are the assistant's project access, so project tools turn on when
/// there is at least one. With none, a private-workspace assistant keeps them
/// off and runs with no project access.
pub fn project_consented_roots(workspace: &mut Map<String, Value>, roots: &[PathBuf]) {
    if !roots.is_empty() {
        workspace.insert("projectToolsEnabled".to_string(), Value::Bool(true));
    }
    workspace.insert(
        "consentedRoots".to_string(),
        Value::Array(
            roots
                .iter()
                .map(|root| Value::String(root.to_string_lossy().into_owned()))
                .collect(),
        ),
    );
}

fn validated_project_dir(root: &Path) -> Result<PathBuf> {
    let root = std::fs::canonicalize(root)
        .with_context(|| format!("could not resolve project directory {}", root.display()))?;
    if !root.is_dir() {
        return Err(anyhow!(
            "project path is not a directory: {}",
            root.display()
        ));
    }
    Ok(root)
}

fn env_project_root() -> Option<PathBuf> {
    std::env::var_os("HARN_PROJECT_ROOT")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
}

fn project_root() -> PathBuf {
    env_project_root()
        .or_else(|| std::env::current_dir().ok())
        .unwrap_or_else(|| PathBuf::from("."))
}

/// The assistant workspace Burin provisions itself, inside the user's own home.
///
/// `BURIN_ASSISTANT_WORKSPACE` points at a directory the user chose, which is
/// deliberately not covered here: only the directory Burin creates gets the
/// standing that comes with having created it.
pub fn default_assistant_workspace_root() -> Option<PathBuf> {
    crate::paths::burin_home().map(|root| root.join("assistant-workspace"))
}

fn private_assistant_root() -> Result<PathBuf> {
    if let Some(value) = std::env::var_os(ASSISTANT_WORKSPACE_ENV).filter(|value| !value.is_empty())
    {
        return Ok(PathBuf::from(value));
    }
    default_assistant_workspace_root()
        .ok_or_else(|| anyhow!("--assistant could not resolve the Burin home directory"))
}

fn prepare_private_workspace(root: &Path) -> Result<()> {
    std::fs::create_dir_all(root)
        .with_context(|| format!("could not create assistant workspace {}", root.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).with_context(
            || {
                format!(
                    "could not make assistant workspace private: {}",
                    root.display()
                )
            },
        )?;
    }
    let marker = root.join("README.md");
    if !marker.exists() {
        std::fs::write(
            &marker,
            "# Burin Assistant Workspace\n\nPrivate local files for assistant sessions opened without a project folder.\n",
        )
        .with_context(|| format!("could not initialize {}", marker.display()))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_env::EnvGuard;

    #[test]
    fn assistant_without_a_project_uses_the_private_root_with_project_tools_off() {
        let guard = EnvGuard::new(&["BURIN_ASSISTANT_WORKSPACE"]);
        let temp = tempfile::tempdir().unwrap();
        guard.set("BURIN_ASSISTANT_WORKSPACE", temp.path().join("assistant"));
        let selection = WorkspaceSelection::assistant_over(None).unwrap();
        assert_eq!(selection.root, temp.path().join("assistant"));
        assert!(selection.root.join("README.md").is_file());
        assert_eq!(selection.resume_arguments(), vec!["--assistant"]);
        let overlay = selection.pipeline_input_overlay();
        assert_eq!(overlay["workspace"]["mode"], "assistant");
        assert_eq!(overlay["workspace"]["projectToolsEnabled"], false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&selection.root)
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o700
            );
        }
    }

    #[test]
    fn assistant_with_an_explicit_project_keeps_project_tools_on() {
        let guard = EnvGuard::new(&["HARN_PROJECT_ROOT", "BURIN_ASSISTANT_WORKSPACE"]);
        let temp = tempfile::tempdir().unwrap();
        guard.set("HARN_PROJECT_ROOT", "/must/not/win");
        guard.set("BURIN_ASSISTANT_WORKSPACE", temp.path().join("unused"));
        let selection = WorkspaceSelection::resolve_assistant(Some(temp.path())).unwrap();
        let canonical = std::fs::canonicalize(temp.path()).unwrap();
        assert_eq!(selection.mode, WorkspaceMode::Assistant);
        assert_eq!(selection.root, canonical);
        assert!(selection.project_tools_enabled);
        assert!(!temp.path().join("unused").exists());
        assert_eq!(
            selection.resume_arguments(),
            vec![
                "--assistant".to_string(),
                canonical.to_string_lossy().into_owned()
            ]
        );
    }

    #[test]
    fn assistant_follows_harn_project_root_before_the_private_workspace() {
        let guard = EnvGuard::new(&["HARN_PROJECT_ROOT"]);
        guard.set("HARN_PROJECT_ROOT", "/tmp/example-project");
        let selection = WorkspaceSelection::resolve_assistant(None).unwrap();
        assert_eq!(selection.root, PathBuf::from("/tmp/example-project"));
        assert!(selection.project_tools_enabled);
    }

    #[test]
    fn project_mode_preserves_explicit_project_root() {
        let guard = EnvGuard::new(&["HARN_PROJECT_ROOT"]);
        guard.set("HARN_PROJECT_ROOT", "/tmp/example-project");
        let selection = WorkspaceSelection::resolve_project(None).unwrap();
        assert_eq!(selection.root, PathBuf::from("/tmp/example-project"));
        assert_eq!(
            selection.pipeline_input_overlay()["workspace"]["projectToolsEnabled"],
            true
        );
    }

    #[test]
    fn explicit_cli_project_root_is_validated_and_canonicalized() {
        let guard = EnvGuard::new(&["HARN_PROJECT_ROOT"]);
        let temp = tempfile::tempdir().unwrap();
        let project = temp.path().join("project");
        std::fs::create_dir(&project).unwrap();
        guard.set("HARN_PROJECT_ROOT", "/must/not/win");

        let selection = WorkspaceSelection::resolve_project(Some(&project)).unwrap();
        assert_eq!(selection.root, std::fs::canonicalize(project).unwrap());
        assert_eq!(selection.mode, WorkspaceMode::Project);
    }

    #[test]
    fn explicit_cli_project_root_rejects_files_and_missing_paths() {
        let temp = tempfile::tempdir().unwrap();
        let file = temp.path().join("not-a-directory");
        std::fs::write(&file, "fixture").unwrap();

        let file_error = WorkspaceSelection::resolve_project(Some(&file)).unwrap_err();
        assert!(file_error.to_string().contains("not a directory"));
        let missing_error =
            WorkspaceSelection::resolve_assistant(Some(&temp.path().join("missing"))).unwrap_err();
        assert!(missing_error
            .to_string()
            .contains("could not resolve project directory"));
    }

    /// The workspace record is a schema contract with the Harn reader. Both
    /// sides read the same vectors; the Harn half lives in
    /// `pipeline-tests/tests/test_assistant_workspace_tools.harn`.
    #[test]
    fn the_workspace_record_matches_the_shared_vectors() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../spec/workspace-record-vectors.json");
        let vectors: Value =
            serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        let vectors = vectors["vectors"].as_array().unwrap();
        assert!(vectors.len() >= 3, "{}", path.display());
        for vector in vectors {
            let record = &vector["record"];
            let selection = WorkspaceSelection {
                mode: match record["mode"].as_str().unwrap() {
                    "project" => WorkspaceMode::Project,
                    "assistant" => WorkspaceMode::Assistant,
                    other => panic!("unknown mode {other}"),
                },
                root: PathBuf::from(record["root"].as_str().unwrap()),
                project_tools_enabled: vector["selected"]["projectToolsEnabled"]
                    .as_bool()
                    .unwrap_or_else(|| record["projectToolsEnabled"].as_bool().unwrap()),
            };
            let roots: Vec<PathBuf> = record["consentedRoots"]
                .as_array()
                .unwrap()
                .iter()
                .map(|root| PathBuf::from(root.as_str().unwrap()))
                .collect();
            let mut written = selection.pipeline_input_overlay()["workspace"]
                .as_object()
                .unwrap()
                .clone();
            if !roots.is_empty() {
                project_consented_roots(&mut written, &roots);
            }
            assert_eq!(&Value::Object(written), record, "{}", vector["name"]);
        }
    }
}
