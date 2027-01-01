//! Catalog-filtered provider runtime environment helpers.
//!
//! Harn owns provider/model metadata. The TUI only projects that catalog into
//! the process environment Harn already reads, and only for provider-declared
//! credential/base-url keys so arbitrary `.env` contents never become ambient.

use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;

use serde_json::{Map, Value};

use crate::model_catalog::ProviderCatalog;
use crate::paths;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DotenvLoadReport {
    pub path: Option<PathBuf>,
    pub loaded: Vec<String>,
    pub preserved_existing: Vec<String>,
}

impl DotenvLoadReport {
    pub fn loaded_any(&self) -> bool {
        !self.loaded.is_empty()
    }
}

pub fn catalog_runtime_env_keys(catalog: &ProviderCatalog) -> BTreeSet<String> {
    let mut keys = catalog_credential_env_keys(catalog);
    for provider in &catalog.providers {
        if let Some(key) = &provider.endpoint.base_url_env {
            insert_env_key(&mut keys, key);
        }
    }
    keys
}

/// API-key alternatives and independent SDK credential inputs declared by
/// Harn's provider catalog. This census must not select a single API key.
///
/// Callers use this projection when the values require stricter handling than
/// non-secret provider settings such as endpoint overrides.
pub fn catalog_credential_env_keys(catalog: &ProviderCatalog) -> BTreeSet<String> {
    let mut keys = BTreeSet::new();
    for provider in &catalog.providers {
        for key in provider
            .auth
            .env
            .iter()
            .chain(&provider.auth.credential_env)
        {
            insert_env_key(&mut keys, key);
        }
    }
    keys
}

/// Resolve only catalog-declared dotenv values that a child provider process
/// still needs. Existing process values keep precedence, and the raw values
/// are attached to that child rather than made ambient in the Burin process.
pub fn catalog_child_environment(
    project_root: &str,
    catalog: &ProviderCatalog,
) -> BTreeMap<String, String> {
    let keys = catalog_runtime_env_keys(catalog);
    dotenv_environment_for_keys(project_root, &keys)
        .into_iter()
        .filter(|(key, _)| !process_env_has_value(key))
        .collect()
}

/// Read declared dotenv inputs without reading or changing their process values.
/// The launcher combines these values with its own captured exports.
pub fn dotenv_environment_for_keys(
    project_root: &str,
    keys: &BTreeSet<String>,
) -> BTreeMap<String, String> {
    first_dotenv_values(project_root, keys)
        .map(|(_, values)| values)
        .unwrap_or_default()
}

pub fn load_dotenv_for_keys(project_root: &str, keys: &BTreeSet<String>) -> DotenvLoadReport {
    let Some((path, values)) = first_dotenv_values(project_root, keys) else {
        return DotenvLoadReport::default();
    };
    let mut loaded = Vec::new();
    let mut preserved_existing = Vec::new();
    for (key, value) in values {
        if process_env_has_value(&key) {
            preserved_existing.push(key);
            continue;
        }
        // SAFETY: model resolution runs during single-threaded startup or UI
        // event handling before Harn reads the next provider request.
        std::env::set_var(&key, value);
        loaded.push(key);
    }
    DotenvLoadReport {
        path: Some(path),
        loaded,
        preserved_existing,
    }
}

/// Return catalog-filtered diagnostics while projecting credential-bearing
/// keys to presence facts. Non-secret settings such as endpoint overrides
/// retain their values because health pipelines need them for routing checks.
pub fn dotenv_diagnostics_snapshot(
    project_root: &str,
    keys: &BTreeSet<String>,
    credential_keys: &BTreeSet<String>,
) -> Map<String, Value> {
    first_dotenv_values(project_root, keys)
        .map(|(_, values)| {
            values
                .into_iter()
                .map(|(key, value)| {
                    let diagnostic = if credential_keys.contains(&key) {
                        Value::Bool(true)
                    } else {
                        Value::String(value)
                    };
                    (key, diagnostic)
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Absolute path of the dotenv file the diagnostics snapshot was read from.
/// Health surfaces name this file so a person knows which one to edit; a
/// bare `.env` label cannot tell a project file from the user fallback.
pub fn dotenv_diagnostics_path(project_root: &str, keys: &BTreeSet<String>) -> Option<PathBuf> {
    first_dotenv_values(project_root, keys).map(|(path, _)| path)
}

pub fn dotenv_path_with_any_key(project_root: &str, names: &[String]) -> Option<PathBuf> {
    if names.is_empty() {
        return None;
    }
    let keys = names
        .iter()
        .filter(|name| valid_env_key(name))
        .cloned()
        .collect::<BTreeSet<_>>();
    first_dotenv_values(project_root, &keys).map(|(path, _)| path)
}

/// Resolve the first non-empty value for a bounded list of environment names
/// from the canonical dotenv precedence. Callers must validate names before
/// this boundary and must never log the returned value.
pub fn dotenv_value_for_names(project_root: &str, names: &[String]) -> Option<(String, String)> {
    if names.is_empty() {
        return None;
    }
    let keys = names
        .iter()
        .filter(|name| valid_env_key(name))
        .cloned()
        .collect::<BTreeSet<_>>();
    let (_, values) = first_dotenv_values(project_root, &keys)?;
    names
        .iter()
        .find_map(|name| values.get(name).cloned().map(|value| (name.clone(), value)))
}

/// The durable last hop of the credential precedence order.
///
/// The store adapter itself lives above this crate — it needs the host's
/// keychain and private-file machinery, which depend on this crate — so the
/// *order* is owned here and the final hop is supplied by whichever caller
/// already holds a store. One owner decides where a credential may come from;
/// the host still owns how the durable store works.
pub trait DurableCredentialSource {
    /// The stored credential for `account`, `Ok(None)` when it is absent, or
    /// `Err` with a non-secret message when the store could not be read.
    ///
    /// "Unreadable" stays distinct from "absent" here so each caller can pick
    /// its own policy: the `credentials.get` op surfaces the failure, while
    /// preflight treats it as absent rather than failing model resolution on a
    /// store that timed out.
    fn credential(&self, account: &str) -> Result<Option<String>, String>;

    /// Whether `account` is held by the store, answered **without reading the
    /// secret**.
    ///
    /// Presence and value are separate questions because on macOS they cost
    /// different things: enumerating `com.burin` generic-password attributes
    /// raises no Keychain access dialog, while reading one item's data raises
    /// one per item whose ACL does not already trust this binary. The picker
    /// asks the presence question once per catalog provider — 38 of them — so
    /// answering it with value reads is what turned opening `/model` into a
    /// burst of Keychain prompts.
    ///
    /// The default answers it with a value read, which is correct for stores
    /// where the two cost the same (the fallback file, test stubs). A store
    /// backed by an operating-system keychain overrides it.
    fn has_credential(&self, account: &str) -> Result<bool, String> {
        Ok(self
            .credential(account)?
            .is_some_and(|value| !value.trim().is_empty()))
    }
}

/// Where a resolved credential came from. Carries provenance, never a secret.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CredentialSource {
    Environment(String),
    Dotenv(String),
    DurableStore,
}

impl CredentialSource {
    /// A non-secret label naming the step that supplied the credential.
    pub fn label(&self) -> String {
        match self {
            Self::Environment(name) => format!("environment:{name}"),
            Self::Dotenv(name) => format!("dotenv:{name}"),
            Self::DurableStore => "credential-store".to_string(),
        }
    }
}

/// Resolve a credential through the one documented precedence order: process
/// environment, then the dotenv chain, then the durable store.
///
/// This is the single owner of that order. The `credentials.get` host op and
/// model preflight both route through it, so the two cannot disagree about
/// whether the same credential exists — they did before, because preflight
/// stopped after the environment and never reached the store.
///
/// `Err` carries a non-secret message from an unreadable durable store; it is
/// reached only after the environment and dotenv steps found nothing.
///
/// Callers must never log the returned value.
pub fn resolve_credential(
    project_root: &str,
    account: &str,
    environment_names: &[String],
    durable: Option<&dyn DurableCredentialSource>,
) -> Result<Option<(CredentialSource, String)>, String> {
    for name in environment_names {
        if let Some(value) = std::env::var(name)
            .ok()
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty())
        {
            return Ok(Some((CredentialSource::Environment(name.clone()), value)));
        }
    }
    if let Some((name, value)) = dotenv_value_for_names(project_root, environment_names) {
        return Ok(Some((CredentialSource::Dotenv(name), value)));
    }
    let Some(durable) = durable else {
        return Ok(None);
    };
    Ok(durable
        .credential(account)?
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .map(|value| (CredentialSource::DurableStore, value)))
}

/// Whether a credential is available anywhere in the precedence order.
///
/// Answers the presence question without handing the secret back to a caller
/// that only needs a yes or no, and — at the durable hop — without reading the
/// secret at all: it asks [`DurableCredentialSource::has_credential`], so a
/// keychain-backed store can answer from its account listing instead of
/// decrypting one item per provider. A durable store that cannot be read counts
/// as "not available" — presence is the only question this answers, and the
/// caller is on a path that must not fail on an unreachable store.
///
/// The precedence order is still the one `resolve_credential` owns; only the
/// final hop's question changes from "what is it" to "is it there".
pub fn credential_is_available(
    project_root: &str,
    account: &str,
    environment_names: &[String],
    durable: Option<&dyn DurableCredentialSource>,
) -> bool {
    for name in environment_names {
        if std::env::var(name)
            .ok()
            .is_some_and(|value| !value.trim().is_empty())
        {
            return true;
        }
    }
    if dotenv_value_for_names(project_root, environment_names).is_some() {
        return true;
    }
    durable.is_some_and(|durable| durable.has_credential(account).unwrap_or(false))
}

pub fn parse_dotenv_contents(contents: &str, keys: &BTreeSet<String>) -> BTreeMap<String, String> {
    let mut values = BTreeMap::new();
    for entry in dotenvy::from_read_iter(contents.as_bytes()) {
        let Ok((key, value)) = entry else {
            continue;
        };
        if !keys.contains(&key) || value.is_empty() || has_forbidden_secret_control_chars(&value) {
            continue;
        }
        values.insert(key, value);
    }
    values
}

fn first_dotenv_values(
    project_root: &str,
    keys: &BTreeSet<String>,
) -> Option<(PathBuf, BTreeMap<String, String>)> {
    if keys.is_empty() {
        return None;
    }
    dotenv_candidates(project_root)
        .into_iter()
        .filter(|path| crate::process_identity::may_read_key_file(path))
        .find_map(|path| {
            let contents = std::fs::read_to_string(&path).ok()?;
            let values = parse_dotenv_contents(&contents, keys);
            (!values.is_empty()).then_some((path, values))
        })
}

/// Whether `project_root` has a `.env` that waits for the folder to be trusted.
/// Looks only at whether the file exists.
pub fn dotenv_awaits_trust(project_root: &str) -> bool {
    let root = std::path::Path::new(project_root);
    crate::workspace_authority::WorkspaceAuthority::current().reads_project_config()
        && !crate::workspace_trust::allows_project_programs(root)
        && root.join(".env").is_file()
}

/// Canonical explicit `.env` pointer, shared with the eval tooling
/// (`scripts/harnw`, `scripts/run-eval.sh`, `scripts/provider-key-preflight.mjs`).
/// When set it is the single source of truth for provider credentials, so the
/// same rich `.env` is read no matter which `project_root` the TUI/headless
/// binary runs against — the thin `~/.burin/.env` fallback can no longer shadow
/// it. `BURIN_EVAL_ENV_FILE` is the primary name; `BURIN_EVAL_DOTENV_PATH` is a
/// long-standing alias kept in agreement with the scripts.
const CANONICAL_ENV_FILE_ENVS: [&str; 2] = ["BURIN_EVAL_ENV_FILE", "BURIN_EVAL_DOTENV_PATH"];

fn dotenv_candidates(project_root: &str) -> Vec<PathBuf> {
    let mut candidates = Vec::new();
    // Canonical explicit pointer wins so every host reads the same file.
    for name in CANONICAL_ENV_FILE_ENVS {
        if let Some(value) = non_empty_env(name) {
            candidates.push(PathBuf::from(value));
            break;
        }
    }
    // A project's `.env` could name an endpoint that receives the person's own
    // key, so it counts only while that folder is trusted.
    for root in project_roots(project_root) {
        if crate::workspace_authority::project_config_readable(&root) {
            candidates.push(root.join(".env"));
        }
    }
    // Legacy user-scope fallback (`~/.burin/.env`). Kept last so it can only
    // supply keys the canonical pointer and repo `.env` do not, never shadow
    // them.
    if let Some(dir) = paths::config_dir() {
        candidates.push(dir.join(".env"));
    }
    candidates
}

/// The roots whose `.env` can serve the documented "project `.env`" step, in
/// precedence order.
///
/// Normally there is exactly one: the caller's `project_root`. Assistant mode
/// is the exception that forced this to be a list. It points `project_root` at
/// a private workspace under `~/.burin/` that is not a project and will never
/// hold a `.env`, so the one surface defined by *not* having a project became
/// the one surface that could not read the project credential file (#6255) —
/// a first-run failure for a user who set Burin up in a repo and then started
/// an assistant session from it.
///
/// Swapping the agent's workspace does not move the user's installation, so
/// the directory Burin was actually launched from stays in the precedence.
/// `HARN_PROJECT_ROOT` is the explicit signal for that (the same variable
/// [`crate::workspace_mode`] reads); the process working directory is the
/// fallback for hosts that do not set it. Both are ordered after
/// `project_root` and deduplicated, so no existing surface changes: when the
/// workspace *is* the project, this returns the single root it always did.
fn project_roots(project_root: &str) -> Vec<PathBuf> {
    let mut roots = vec![PathBuf::from(project_root)];
    let launch_roots = non_empty_env("HARN_PROJECT_ROOT")
        .map(PathBuf::from)
        .into_iter()
        .chain(std::env::current_dir());
    for root in launch_roots {
        if !roots.contains(&root) {
            roots.push(root);
        }
    }
    roots
}

fn non_empty_env(name: &str) -> Option<String> {
    std::env::var(name)
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

fn has_forbidden_secret_control_chars(value: &str) -> bool {
    value.contains('\0') || value.contains('\n') || value.contains('\r')
}

fn insert_env_key(keys: &mut BTreeSet<String>, key: &str) {
    if valid_env_key(key) {
        keys.insert(key.to_string());
    }
}

fn valid_env_key(key: &str) -> bool {
    let key = key.trim();
    !key.is_empty()
        && key
            .chars()
            .all(|ch| ch == '_' || ch.is_ascii_alphanumeric())
}

fn process_env_has_value(key: &str) -> bool {
    std::env::var(key)
        .ok()
        .is_some_and(|value| !value.trim().is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_env::EnvGuard;

    #[test]
    fn child_environment_is_catalog_bounded_and_not_made_ambient() {
        let dir = tempfile::tempdir().unwrap();
        crate::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
        let _env = EnvGuard::new(&[
            "BURIN_EVAL_ENV_FILE",
            "BURIN_EVAL_DOTENV_PATH",
            "BURIN_CHILD_TEST_API_KEY",
            "BURIN_CHILD_TEST_SDK_TOKEN",
            "BURIN_CHILD_TEST_SDK_PROFILE",
        ]);
        std::fs::write(
            dir.path().join(".env"),
            "BURIN_CHILD_TEST_API_KEY=child-only\nBURIN_CHILD_TEST_SDK_TOKEN=sdk-token\nBURIN_CHILD_TEST_SDK_PROFILE=sdk-profile\nUNRELATED_SECRET=excluded\n",
        )
        .unwrap();
        let catalog = crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
            r#"{
                "schema_version": 2,
                "schema": "test",
                "generated_by": "test",
                "providers": [{
                    "id": "fixture",
                    "display_name": "Fixture",
                    "classification": "hosted",
                    "auth": {
                        "style": "bearer",
                        "env": ["BURIN_CHILD_TEST_API_KEY"],
                        "credential_env": ["BURIN_CHILD_TEST_SDK_TOKEN", "BURIN_CHILD_TEST_SDK_PROFILE"],
                        "required": true
                    }
                }],
                "models": [],
                "aliases": [],
                "variants": []
            }"#,
        )
        .expect("catalog");

        let child = catalog_child_environment(dir.path().to_str().unwrap(), &catalog);

        crate::test_env::assert_key(
            child.get("BURIN_CHILD_TEST_API_KEY").map(String::as_str),
            Some("child-only"),
            "the key files",
        );
        assert!(!child.contains_key("UNRELATED_SECRET"));
        assert!(std::env::var_os("BURIN_CHILD_TEST_API_KEY").is_none());
        crate::test_env::assert_key(
            child.get("BURIN_CHILD_TEST_SDK_TOKEN").map(String::as_str),
            Some("sdk-token"),
            "the key files",
        );
        assert_eq!(
            child
                .get("BURIN_CHILD_TEST_SDK_PROFILE")
                .map(String::as_str),
            Some("sdk-profile")
        );
        assert!(std::env::var_os("BURIN_CHILD_TEST_SDK_TOKEN").is_none());
        assert!(std::env::var_os("BURIN_CHILD_TEST_SDK_PROFILE").is_none());
    }

    #[test]
    fn parser_only_returns_requested_non_empty_keys() {
        let keys = BTreeSet::from([
            "OPENROUTER_API_KEY".to_string(),
            "OPENROUTER_BASE_URL".to_string(),
            "BAD_NEWLINE".to_string(),
        ]);
        let parsed = parse_dotenv_contents(
            r#"
UNRELATED_API_KEY=secret
export OPENROUTER_API_KEY="sk-test"
OPENROUTER_BASE_URL=https://openrouter.ai/api/v1 # trailing comment
BAD_NEWLINE="bad\nsecret"
"#,
            &keys,
        );

        crate::test_env::assert_key(
            parsed.get("OPENROUTER_API_KEY").map(String::as_str),
            Some("sk-test"),
            "the key files",
        );
        crate::test_env::assert_key(
            parsed.get("OPENROUTER_BASE_URL").map(String::as_str),
            Some("https://openrouter.ai/api/v1"),
            "the key files",
        );
        assert!(!parsed.contains_key("BAD_NEWLINE"));
        assert!(!parsed.contains_key("UNRELATED_API_KEY"));
    }

    #[test]
    fn canonical_env_file_override_precedes_project_and_user_dotenv() {
        // A thin project `.env` (mimicking a scenario workspace) must not
        // shadow the rich canonical pointer: the override is consulted first,
        // so its keys win.
        let canonical_dir = tempfile::tempdir().unwrap();
        let project_dir = tempfile::tempdir().unwrap();
        std::fs::write(
            canonical_dir.path().join("canonical.env"),
            "MOONSHOT_API_KEY=from-canonical\n",
        )
        .unwrap();
        std::fs::write(
            project_dir.path().join(".env"),
            "OPENAI_API_KEY=from-project\n",
        )
        .unwrap();

        let _env = EnvGuard::new(&[
            "BURIN_EVAL_ENV_FILE",
            "BURIN_EVAL_DOTENV_PATH",
            "MOONSHOT_API_KEY",
            "OPENAI_API_KEY",
        ]);
        std::env::set_var(
            "BURIN_EVAL_ENV_FILE",
            canonical_dir.path().join("canonical.env"),
        );
        let keys = BTreeSet::from(["MOONSHOT_API_KEY".to_string(), "OPENAI_API_KEY".to_string()]);

        // The canonical pointer supplies MOONSHOT even though the project
        // `.env` only carries OPENAI. first_dotenv_values returns the first
        // candidate with any requested key — that is the override.
        let report = load_dotenv_for_keys(project_dir.path().to_str().unwrap(), &keys);
        assert_eq!(
            report.path,
            Some(canonical_dir.path().join("canonical.env"))
        );
        assert_eq!(report.loaded, vec!["MOONSHOT_API_KEY".to_string()]);
        crate::test_env::assert_key(
            std::env::var("MOONSHOT_API_KEY").as_deref(),
            Ok("from-canonical"),
            "the key files",
        );
    }

    #[test]
    fn loader_preserves_existing_env_and_loads_missing_keys() {
        let dir = tempfile::tempdir().unwrap();
        crate::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
        let _env = EnvGuard::new(&["BURIN_TEST_EXISTING", "BURIN_TEST_MISSING"]);
        std::env::set_var("BURIN_TEST_EXISTING", "from-process");
        std::fs::write(
            dir.path().join(".env"),
            "BURIN_TEST_EXISTING=from-dotenv\nBURIN_TEST_MISSING=from-dotenv\n",
        )
        .unwrap();
        let keys = BTreeSet::from([
            "BURIN_TEST_EXISTING".to_string(),
            "BURIN_TEST_MISSING".to_string(),
        ]);

        let report = load_dotenv_for_keys(dir.path().to_str().unwrap(), &keys);

        assert_eq!(report.path, Some(dir.path().join(".env")));
        assert_eq!(report.loaded, vec!["BURIN_TEST_MISSING".to_string()]);
        assert_eq!(
            report.preserved_existing,
            vec!["BURIN_TEST_EXISTING".to_string()]
        );
        assert_eq!(
            std::env::var("BURIN_TEST_EXISTING").as_deref(),
            Ok("from-process")
        );
        assert_eq!(
            std::env::var("BURIN_TEST_MISSING").as_deref(),
            Ok("from-dotenv")
        );
    }

    #[test]
    fn bounded_value_lookup_uses_canonical_precedence_and_requested_order() {
        let canonical_dir = tempfile::tempdir().unwrap();
        let project_dir = tempfile::tempdir().unwrap();
        let canonical_path = canonical_dir.path().join("canonical.env");
        std::fs::write(
            &canonical_path,
            "FIRST_CONNECTOR_KEY=from-canonical-first\nSECOND_CONNECTOR_KEY=from-canonical-second\n",
        )
        .unwrap();
        std::fs::write(
            project_dir.path().join(".env"),
            "FIRST_CONNECTOR_KEY=from-project\n",
        )
        .unwrap();
        let _env = EnvGuard::new(&["BURIN_EVAL_ENV_FILE", "BURIN_EVAL_DOTENV_PATH"]);
        std::env::set_var("BURIN_EVAL_ENV_FILE", &canonical_path);

        let resolved = dotenv_value_for_names(
            project_dir.path().to_str().unwrap(),
            &[
                "SECOND_CONNECTOR_KEY".to_string(),
                "FIRST_CONNECTOR_KEY".to_string(),
            ],
        );

        crate::test_env::assert_key(
            resolved,
            Some((
                "SECOND_CONNECTOR_KEY".to_string(),
                "from-canonical-second".to_string(),
            )),
            "the key files",
        );
    }

    /// REGRESSION GUARD (#6255): assistant mode hands a private workspace as
    /// the root, and that workspace holds no `.env` and never will. The
    /// project the user launched from must still supply the credential, or the
    /// one surface defined by having no project is the one surface that cannot
    /// be configured.
    #[test]
    fn assistant_workspace_root_still_reaches_the_launch_project_dotenv() {
        let assistant_workspace = tempfile::tempdir().unwrap();
        let launch_project = tempfile::tempdir().unwrap();
        std::fs::write(
            launch_project.path().join(".env"),
            "BURIN_TEST_ASSISTANT_REACH_KEY=from-launch-project\n",
        )
        .unwrap();
        let _env = EnvGuard::new(&[
            "BURIN_EVAL_ENV_FILE",
            "BURIN_EVAL_DOTENV_PATH",
            "HARN_PROJECT_ROOT",
        ]);
        std::env::set_var("HARN_PROJECT_ROOT", launch_project.path());

        let resolve = || {
            dotenv_value_for_names(
                assistant_workspace.path().to_str().unwrap(),
                &["BURIN_TEST_ASSISTANT_REACH_KEY".to_string()],
            )
        };
        assert_eq!(
            resolve(),
            None,
            "each folder's .env waits for its own trust"
        );
        crate::workspace_trust::declare_trusted_for_run(&launch_project.path().to_string_lossy());
        let resolved = resolve();

        crate::test_env::assert_key(
            resolved,
            Some((
                "BURIN_TEST_ASSISTANT_REACH_KEY".to_string(),
                "from-launch-project".to_string(),
            )),
            "the key files",
        );
    }

    /// The launch project is a fallback, never a shadow: a key present in the
    /// caller's own root keeps winning.
    #[test]
    fn caller_root_dotenv_outranks_the_launch_project_dotenv() {
        let caller_root = tempfile::tempdir().unwrap();
        crate::workspace_trust::declare_trusted_for_run(&caller_root.path().to_string_lossy());
        let launch_project = tempfile::tempdir().unwrap();
        crate::workspace_trust::declare_trusted_for_run(&launch_project.path().to_string_lossy());
        std::fs::write(
            caller_root.path().join(".env"),
            "BURIN_TEST_ROOT_PRECEDENCE_KEY=from-caller-root\n",
        )
        .unwrap();
        std::fs::write(
            launch_project.path().join(".env"),
            "BURIN_TEST_ROOT_PRECEDENCE_KEY=from-launch-project\n",
        )
        .unwrap();
        let _env = EnvGuard::new(&[
            "BURIN_EVAL_ENV_FILE",
            "BURIN_EVAL_DOTENV_PATH",
            "HARN_PROJECT_ROOT",
        ]);
        std::env::set_var("HARN_PROJECT_ROOT", launch_project.path());

        let resolved = dotenv_value_for_names(
            caller_root.path().to_str().unwrap(),
            &["BURIN_TEST_ROOT_PRECEDENCE_KEY".to_string()],
        );

        crate::test_env::assert_key(
            resolved,
            Some((
                "BURIN_TEST_ROOT_PRECEDENCE_KEY".to_string(),
                "from-caller-root".to_string(),
            )),
            "the key files",
        );
    }

    /// The explicit pointer still outranks every directory-derived candidate,
    /// including the newly added launch project.
    #[test]
    fn canonical_env_file_still_outranks_the_launch_project_dotenv() {
        let canonical_dir = tempfile::tempdir().unwrap();
        let assistant_workspace = tempfile::tempdir().unwrap();
        let launch_project = tempfile::tempdir().unwrap();
        let canonical_path = canonical_dir.path().join("canonical.env");
        std::fs::write(
            &canonical_path,
            "BURIN_TEST_POINTER_WINS_KEY=from-canonical\n",
        )
        .unwrap();
        std::fs::write(
            launch_project.path().join(".env"),
            "BURIN_TEST_POINTER_WINS_KEY=from-launch-project\n",
        )
        .unwrap();
        let _env = EnvGuard::new(&[
            "BURIN_EVAL_ENV_FILE",
            "BURIN_EVAL_DOTENV_PATH",
            "HARN_PROJECT_ROOT",
        ]);
        std::env::set_var("BURIN_EVAL_ENV_FILE", &canonical_path);
        std::env::set_var("HARN_PROJECT_ROOT", launch_project.path());

        let resolved = dotenv_value_for_names(
            assistant_workspace.path().to_str().unwrap(),
            &["BURIN_TEST_POINTER_WINS_KEY".to_string()],
        );

        crate::test_env::assert_key(
            resolved,
            Some((
                "BURIN_TEST_POINTER_WINS_KEY".to_string(),
                "from-canonical".to_string(),
            )),
            "the key files",
        );
    }
}
