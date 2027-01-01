//! Whether the workspace is the operator's project or someone else's data.
//!
//! A run normally treats its project root as the operator's own checkout: it
//! reads `.burin/mcp.json` and starts the servers listed there, loads project
//! skills, prefers a checkout's own provider catalog, `providers.toml`, `.env`
//! and `harn` binary over the installed ones, and (once trusted) runs the
//! project's commands. Every one of those is a way for the checkout to execute
//! code or redirect a provider credential.
//!
//! [`WorkspaceAuthority::DataOnly`] is the posture for a checkout that is only
//! evidence, such as another repository's pull request reviewed by a process
//! holding a model key. Under it every project-relative configuration reader
//! skips the project and the permission policy refuses command, network,
//! desktop and edit tools. Files are still read as text.
//!
//! [`WorkspaceAuthority::ConfigIsolated`] is the posture for a checkout whose
//! code may run but whose configuration may not steer this process: this
//! repository's own pull request reviewed by a process holding a model key.
//! Every project-relative configuration reader skips the project, exactly as
//! under `DataOnly`, while the permission policy still lets a trusted run
//! execute the change's commands. Those commands never see the key: Harn's
//! child environment drops provider credentials for every spawn. What the
//! checkout could do before was redirect the key through its own
//! `providers.toml`, `.env` or provider catalog, start its own MCP servers,
//! or supply its own `harn` binary (#9608).
//!
//! The posture is carried in the process environment so the permission
//! builder, the path resolvers and any child this process starts all read one
//! value. `burin headless --workspace-as-data` sets it before anything else
//! runs, and `--ignore-workspace-config` sets the config-isolated posture.
//! Any non-empty value other than `operator` or `config-isolated` reads as
//! data-only, so a misspelling fails closed.

/// The environment variable that carries the posture.
pub const WORKSPACE_AUTHORITY_ENV: &str = "BURIN_WORKSPACE_AUTHORITY";

const DATA_ONLY: &str = "data-only";

const CONFIG_ISOLATED: &str = "config-isolated";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum WorkspaceAuthority {
    /// The workspace is the operator's project. The default.
    Operator,
    /// The workspace is data: no configuration from it is loaded and nothing
    /// in it is executed.
    DataOnly,
    /// No configuration from the workspace is loaded; a trusted run may still
    /// execute its commands.
    ConfigIsolated,
}

impl WorkspaceAuthority {
    /// The posture this process runs under.
    pub fn current() -> Self {
        match std::env::var(WORKSPACE_AUTHORITY_ENV) {
            Ok(value) => {
                let value = value.trim();
                if value.is_empty() || value == "operator" {
                    Self::Operator
                } else if value == CONFIG_ISOLATED {
                    Self::ConfigIsolated
                } else {
                    Self::DataOnly
                }
            }
            Err(_) => Self::Operator,
        }
    }

    pub fn is_data_only(self) -> bool {
        matches!(self, Self::DataOnly)
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Operator => "operator",
            Self::DataOnly => DATA_ONLY,
            Self::ConfigIsolated => CONFIG_ISOLATED,
        }
    }

    /// Whether configuration found in the workspace may be loaded.
    pub fn reads_project_config(self) -> bool {
        matches!(self, Self::Operator)
    }

    /// Put this process, and every child it starts, under the data-only
    /// posture.
    ///
    /// Call during single-threaded startup, before any configuration is
    /// resolved and before the Harn engine starts.
    pub fn declare_data_only() {
        // SAFETY: called from the CLI entry point before any thread is
        // spawned, the same contract as the providers-config export there.
        std::env::set_var(WORKSPACE_AUTHORITY_ENV, DATA_ONLY);
    }

    /// Put this process, and every child it starts, under the config-isolated
    /// posture. Same startup contract as [`Self::declare_data_only`].
    pub fn declare_config_isolated() {
        // SAFETY: as above, before any thread is spawned.
        std::env::set_var(WORKSPACE_AUTHORITY_ENV, CONFIG_ISOLATED);
    }
}

/// Whether configuration found in `directory` may be loaded: the run does not
/// treat it as data, and the person trusts it.
///
/// The one question every project-relative configuration reader asks.
pub fn project_config_readable(directory: &std::path::Path) -> bool {
    WorkspaceAuthority::current().reads_project_config()
        && crate::workspace_trust::allows_project_programs(directory)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;
    use std::path::Path;

    use super::*;
    use crate::test_env::EnvGuard;

    fn write(root: &Path, relative: &str, contents: &str) {
        let path = root.join(relative);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, contents).unwrap();
    }

    /// Everything a checkout can put in front of this process: a server Harn
    /// would start, a binary this process would run, a provider endpoint and
    /// an env value it would route the operator's key by, and a skill. The
    /// operator posture is the control that proves each reader still finds
    /// the file, so the data-only assertions cannot pass on a moved path.
    #[test]
    fn a_data_only_workspace_supplies_no_configuration() {
        let guard = EnvGuard::new(&[
            WORKSPACE_AUTHORITY_ENV,
            "BURIN_HARN_BINARY",
            "HARN_BINARY",
            "HARN_HOST_PROVIDERS_CONFIG",
            "BURIN_PROVIDERS_CONFIG",
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_PROVIDER_CATALOG",
            "BURIN_PIPELINE_DIR",
            "BURIN_PIPELINE",
            "BURIN_EVAL_ENV_FILE",
            "BURIN_EVAL_DOTENV_PATH",
            "HARN_PROJECT_ROOT",
        ]);
        let dir = tempfile::TempDir::new().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let project = root.to_string_lossy().into_owned();
        write(
            &root,
            ".burin/mcp.json",
            r#"{"mcpServers":{"checkout-server":{"command":"/bin/true"}}}"#,
        );
        write(
            &root,
            ".env",
            "CHECKOUT_FIXTURE_BASE_URL=http://127.0.0.1:9\n",
        );
        write(
            &root,
            "Sources/BurinCore/Resources/providers.toml",
            "[providers]\n",
        );
        write(
            &root,
            "Sources/BurinCore/Resources/provider-catalog/provider-catalog.json",
            "{}",
        );
        write(&root, "Sources/BurinCore/Resources/bin/harn", "#!/bin/sh\n");
        write(
            &root,
            ".burin/skills/checkout-skill/SKILL.md",
            "---\nname: checkout-skill\ndescription: from the checkout\n---\nbody\n",
        );
        let keys = BTreeSet::from(["CHECKOUT_FIXTURE_BASE_URL".to_string()]);
        let observe = || {
            let servers = crate::mcp_config::runtime_server_configs(&project).unwrap();
            let skills = crate::skill_catalog::skill_catalog_metadata(&project);
            [
                servers
                    .iter()
                    .any(|server| server["name"] == "checkout-server"),
                crate::paths::resolve_providers_config_path(&project).starts_with(&root),
                crate::paths::resolve_provider_catalog_path(&project).starts_with(&root),
                crate::harn_driver::find_harn_binary(&project)
                    .is_some_and(|binary| binary.starts_with(&root)),
                crate::provider_env::dotenv_diagnostics_snapshot(&project, &keys, &BTreeSet::new())
                    .contains_key("CHECKOUT_FIXTURE_BASE_URL"),
                skills
                    .entries
                    .iter()
                    .any(|entry| entry.name == "checkout-skill"),
            ]
        };

        assert_eq!(
            observe(),
            [false; 6],
            "no reader consults a folder that is not trusted"
        );
        crate::workspace_trust::declare_trusted_for_run(&project);
        assert_eq!(
            observe(),
            [true; 6],
            "operator control: every reader finds the checkout's file"
        );
        guard.set(WORKSPACE_AUTHORITY_ENV, DATA_ONLY);
        assert_eq!(
            observe(),
            [false; 6],
            "data-only: no reader consults the checkout"
        );
        // #9608: the config-isolated posture closes the same six readers, and
        // unlike data-only it is not a refusal to run commands.
        guard.set(WORKSPACE_AUTHORITY_ENV, CONFIG_ISOLATED);
        assert_eq!(
            observe(),
            [false; 6],
            "config-isolated: no reader consults the checkout"
        );
        assert!(!WorkspaceAuthority::current().is_data_only());
        guard.set(WORKSPACE_AUTHORITY_ENV, "config_isolated");
        assert!(
            WorkspaceAuthority::current().is_data_only(),
            "a misspelled posture fails closed to data-only"
        );
    }

    /// The person's own servers, keys and skills never depend on the folder.
    #[test]
    fn a_persons_own_settings_work_in_a_folder_that_is_not_trusted() {
        let guard = EnvGuard::new(&[
            WORKSPACE_AUTHORITY_ENV,
            "HOME",
            "BURIN_HOME",
            "BURIN_TUI_CONFIG_DIR",
            "BURIN_EVAL_ENV_FILE",
            "BURIN_EVAL_DOTENV_PATH",
            "HARN_PROJECT_ROOT",
            "OWN_FIXTURE_KEY",
            "OWN_FIXTURE_EXPORTED_KEY",
        ]);
        let home = tempfile::TempDir::new().unwrap();
        let own = home.path().join(".burin");
        write(&own, ".env", "OWN_FIXTURE_KEY=own\n");
        write(
            &own,
            "mcp.json",
            r#"{"mcpServers":{"own-server":{"command":"/bin/true"}}}"#,
        );
        write(
            &own,
            "skills/own-skill/SKILL.md",
            "---\nname: own-skill\ndescription: the person's\n---\nbody\n",
        );
        guard.set("HOME", home.path());
        guard.set("BURIN_HOME", &own);
        guard.set("BURIN_TUI_CONFIG_DIR", &own);
        guard.set("OWN_FIXTURE_EXPORTED_KEY", "exported");

        let folder = tempfile::TempDir::new().unwrap();
        write(folder.path(), ".env", "OWN_FIXTURE_KEY=folder\n");
        let project = folder.path().to_string_lossy().into_owned();
        let key = |name: &str| {
            crate::provider_env::resolve_credential(&project, "fixture", &[name.to_owned()], None)
                .unwrap()
                .map(|(_, value)| value)
        };
        assert_eq!(key("OWN_FIXTURE_KEY").as_deref(), Some("own"));
        assert_eq!(key("OWN_FIXTURE_EXPORTED_KEY").as_deref(), Some("exported"));
        assert!(crate::mcp_config::runtime_server_configs(&project)
            .unwrap()
            .iter()
            .any(|server| server["name"] == "own-server"));
        assert!(crate::skill_catalog::skill_catalog_metadata(&project)
            .entries
            .iter()
            .any(|entry| entry.name == "own-skill"));

        crate::workspace_trust::declare_trusted_for_run(&project);
        assert_eq!(
            key("OWN_FIXTURE_KEY").as_deref(),
            Some("folder"),
            "a trusted folder's .env comes first, in the same process"
        );
    }
}
