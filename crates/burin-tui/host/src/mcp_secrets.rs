//! Harn-compatible MCP OAuth client-secret storage.
//!
//! `mcp.json` stores only `auth.client_secret_id`; Harn resolves that id through
//! its keyring-backed secret provider. This module mirrors Harn's keyring
//! service/account derivation so the TUI can populate the referenced secret
//! without putting secret bytes in argv or terminal output.

use std::collections::BTreeMap;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

const SECRET_NAMESPACE_ENV: &str = "HARN_SECRET_NAMESPACE";
const FILE_STORE_PATH_ENV: &str = "BURIN_MCP_CLIENT_SECRET_STORE_PATH";
const MANIFEST_NAME: &str = "harn.toml";
const MAX_PARENT_DIRS: usize = 16;

#[derive(Debug, Clone)]
pub struct McpClientSecretStore {
    project_root: PathBuf,
    file_store_path: Option<PathBuf>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct SecretId {
    namespace: String,
    name: String,
    version: Option<u64>,
}

/// `BURIN_MCP_CLIENT_SECRET_STORE_PATH` redirects OAuth client secrets away from
/// the OS keyring into a plain JSON file. It is a test-only fixture: nothing in
/// the product or the eval harness sets it.
///
/// Honoring it in a shipped binary would let anything that can set a variable in
/// this process's environment choose the file every MCP client secret is written
/// to — an exfiltration seam, not merely a redirect. It now sits
/// behind the shared test-only gate.
///
/// Pure in its inputs so the release direction is assertable; the ambient answer
/// is not, because every test binary is a debug build.
pub(crate) fn mcp_client_secret_store_override_for(
    configured: Option<&std::ffi::OsStr>,
    allow_test_only_overrides: bool,
) -> Option<PathBuf> {
    if !allow_test_only_overrides {
        return None;
    }
    configured.map(PathBuf::from)
}

impl McpClientSecretStore {
    pub fn new(project_root: impl Into<PathBuf>) -> Self {
        Self {
            project_root: project_root.into(),
            file_store_path: mcp_client_secret_store_override_for(
                non_empty_env(FILE_STORE_PATH_ENV).as_deref(),
                burin_tui_util::test_only_override::test_only_overrides_allowed(),
            ),
        }
    }

    pub fn default_secret_id(server_name: &str) -> String {
        format!("mcp/{}-client-secret", slug(server_name))
    }

    pub fn set_client_secret(&self, secret_id: &str, value: &str) -> io::Result<()> {
        let id = parse_secret_id(secret_id)?;
        if let Some(path) = &self.file_store_path {
            return set_file_secret(path, &service_namespace(&self.project_root), &id, value);
        }
        // Matches Swift's `HarnMCPClientSecretStore.setClientSecret`, which
        // throws rather than silently skipping the write when credential
        // access is switched off.
        if crate::credentials::keychain_disabled() {
            return Err(io::Error::other(
                "MCP client secret storage is disabled for this process",
            ));
        }
        let entry = keyring::Entry::new(&service_namespace(&self.project_root), &account_name(&id))
            .map_err(|error| io::Error::other(format!("create keyring entry: {error}")))?;
        entry
            .set_secret(value.as_bytes())
            .map_err(|error| io::Error::other(format!("store keyring secret: {error}")))
    }

    pub fn get_client_secret(&self, secret_id: &str) -> io::Result<Option<String>> {
        let id = parse_secret_id(secret_id)?;
        if let Some(path) = &self.file_store_path {
            return get_file_secret(path, &service_namespace(&self.project_root), &id);
        }
        // Matches Swift's `HarnMCPClientSecretStore.clientSecret`, which
        // reports "no secret" rather than failing when access is switched off.
        if crate::credentials::keychain_disabled() {
            return Ok(None);
        }
        let entry = keyring::Entry::new(&service_namespace(&self.project_root), &account_name(&id))
            .map_err(|error| io::Error::other(format!("create keyring entry: {error}")))?;
        match entry.get_secret() {
            Ok(bytes) => String::from_utf8(bytes)
                .map(Some)
                .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(error) => Err(io::Error::other(format!("read keyring secret: {error}"))),
        }
    }
}

fn parse_secret_id(raw: &str) -> io::Result<SecretId> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "secret id is required",
        ));
    }
    let (base, version) = match trimmed.rsplit_once('@') {
        Some((base, version)) => {
            let parsed = version.parse::<u64>().map_err(|_| {
                io::Error::new(io::ErrorKind::InvalidInput, "invalid secret id version")
            })?;
            (base, Some(parsed))
        }
        None => (trimmed, None),
    };
    let Some((namespace, name)) = base.split_once('/') else {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "secret id must use namespace/name",
        ));
    };
    if namespace.is_empty() || name.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "secret id must use non-empty namespace/name",
        ));
    }
    Ok(SecretId {
        namespace: namespace.to_string(),
        name: name.to_string(),
        version,
    })
}

fn service_namespace(project_root: &Path) -> String {
    if let Some(namespace) = non_empty_env(SECRET_NAMESPACE_ENV) {
        return namespace.to_string_lossy().into_owned();
    }
    let manifest_dir =
        nearest_manifest_dir(project_root).unwrap_or_else(|| project_root.to_path_buf());
    let leaf = manifest_dir
        .file_name()
        .and_then(|name| name.to_str())
        .filter(|name| !name.is_empty())
        .unwrap_or("workspace");
    format!("harn/{leaf}")
}

fn nearest_manifest_dir(start: &Path) -> Option<PathBuf> {
    let mut cursor = if start.is_dir() {
        start.to_path_buf()
    } else {
        start.parent()?.to_path_buf()
    };
    for _ in 0..MAX_PARENT_DIRS {
        if cursor.join(MANIFEST_NAME).is_file() {
            return Some(cursor);
        }
        if cursor.join(".git").exists() {
            return None;
        }
        let parent = cursor.parent()?.to_path_buf();
        if parent == cursor {
            return None;
        }
        cursor = parent;
    }
    None
}

fn account_name(id: &SecretId) -> String {
    let mut account = format!(
        "{}/{}",
        sanitize_component(&id.namespace),
        sanitize_component(&id.name)
    );
    if let Some(version) = id.version {
        account.push_str("#v");
        account.push_str(&version.to_string());
    }
    account
}

fn sanitize_component(value: &str) -> String {
    let sanitized = value
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.' | ':' | '/') {
                ch
            } else {
                '_'
            }
        })
        .collect::<String>();
    if sanitized.is_empty() {
        "_".to_string()
    } else {
        sanitized
    }
}

fn slug(value: &str) -> String {
    let mut out = String::new();
    let mut pending_dash = false;
    for ch in value.trim().chars().flat_map(char::to_lowercase) {
        if ch.is_ascii_alphanumeric() {
            if pending_dash && !out.is_empty() {
                out.push('-');
            }
            pending_dash = false;
            out.push(ch);
        } else {
            pending_dash = true;
        }
    }
    if out.is_empty() {
        "server".to_string()
    } else {
        out
    }
}

fn file_key(service: &str, id: &SecretId) -> String {
    format!("{service}\u{0}{}", account_name(id))
}

fn read_file(path: &Path) -> io::Result<BTreeMap<String, String>> {
    if !path.exists() {
        return Ok(BTreeMap::new());
    }
    let mut file = std::fs::File::open(path)?;
    let mut text = String::new();
    file.read_to_string(&mut text)?;
    serde_json::from_str(&text).map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))
}

fn write_file(path: &Path, values: &BTreeMap<String, String>) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let data = serde_json::to_vec_pretty(values)
        .map_err(|error| io::Error::other(format!("encode file secret store: {error}")))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(path)?;
        file.write_all(&data)?;
        file.set_permissions(std::fs::Permissions::from_mode(0o600))
    }
    #[cfg(not(unix))]
    {
        std::fs::write(path, data)
    }
}

fn set_file_secret(path: &Path, service: &str, id: &SecretId, value: &str) -> io::Result<()> {
    let mut values = read_file(path)?;
    values.insert(file_key(service, id), value.to_string());
    write_file(path, &values)
}

fn get_file_secret(path: &Path, service: &str, id: &SecretId) -> io::Result<Option<String>> {
    Ok(read_file(path)?.get(&file_key(service, id)).cloned())
}

fn non_empty_env(name: &str) -> Option<std::ffi::OsString> {
    let value = std::env::var_os(name)?;
    if value.is_empty() {
        None
    } else {
        Some(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::test_env::EnvGuard;

    // ---- the secret-store path override is test-only -------

    /// The production direction. Asserted through the pure function because the
    /// ambient one cannot be: a test binary is always a debug build.
    #[test]
    fn a_release_build_ignores_the_client_secret_store_path_override() {
        let configured = std::ffi::OsStr::new("/tmp/attacker-mcp-secrets.json");
        assert_eq!(
            mcp_client_secret_store_override_for(Some(configured), false),
            None,
            "a release build must not let an environment variable choose the \
             file every MCP client secret is written to"
        );
        assert_eq!(
            mcp_client_secret_store_override_for(Some(configured), true),
            Some(PathBuf::from("/tmp/attacker-mcp-secrets.json")),
            "hermetic runs must still get their fixture store"
        );
        assert_eq!(mcp_client_secret_store_override_for(None, true), None);
    }

    /// The decoy. With the path set to a file that must never be written and
    /// every ambient test sentinel exported, a release build resolves no
    /// override, so the store falls back to the OS keyring.
    #[test]
    fn ambient_test_sentinels_cannot_unlock_the_client_secret_store_path() {
        use burin_tui_util::test_only_override::test_only_overrides_allowed_for;

        let env = EnvGuard::new(&[
            FILE_STORE_PATH_ENV,
            "BURIN_TESTING",
            "NODE_ENV",
            "VITEST",
            "CI",
            "TEST",
        ]);
        let decoy = PathBuf::from("/tmp/burin-6476-decoy-mcp-secrets.json");
        env.set(FILE_STORE_PATH_ENV, &decoy);
        env.remove("BURIN_TESTING");
        env.set("NODE_ENV", "test");
        env.set("VITEST", "true");
        env.set("CI", "1");
        env.set("TEST", "1");

        let release_allows =
            test_only_overrides_allowed_for(false, std::env::var("BURIN_TESTING").ok().as_deref());
        assert!(!release_allows);
        assert_eq!(
            mcp_client_secret_store_override_for(
                non_empty_env(FILE_STORE_PATH_ENV).as_deref(),
                release_allows,
            ),
            None,
            "the decoy secret store must be inert in a release build"
        );
        assert!(!decoy.exists(), "the decoy path must never be created");
    }

    #[test]
    fn file_override_round_trips_harn_keyring_account_shape() {
        let dir = tempfile::TempDir::new().unwrap();
        let project = dir.path().join("project");
        std::fs::create_dir_all(&project).unwrap();
        std::fs::write(project.join(MANIFEST_NAME), "").unwrap();
        let path = dir.path().join("secrets.json");
        let env = EnvGuard::new(&[FILE_STORE_PATH_ENV, SECRET_NAMESPACE_ENV]);
        env.set(FILE_STORE_PATH_ENV, &path);

        let store = McpClientSecretStore::new(&project);
        store
            .set_client_secret("mcp/docs-client-secret", "super-secret")
            .unwrap();

        assert_eq!(
            store
                .get_client_secret("mcp/docs-client-secret")
                .unwrap()
                .as_deref(),
            Some("super-secret")
        );
        let raw = std::fs::read_to_string(path).unwrap();
        assert!(raw.contains("harn/project"));
        assert!(raw.contains("mcp/docs-client-secret"));
    }

    #[test]
    fn default_secret_id_slugs_server_names() {
        assert_eq!(
            McpClientSecretStore::default_secret_id("Docs MCP"),
            "mcp/docs-mcp-client-secret"
        );
        assert_eq!(
            McpClientSecretStore::default_secret_id("  "),
            "mcp/server-client-secret"
        );
    }

    /// Canary: this seam reached the login Keychain with no policy check at
    /// all, diverted only by a per-test environment variable. Its Swift twin
    /// has always consulted `SystemCredentialAccessPolicy`, so a run could
    /// have one surface honour the opt-out while the other wrote for real.
    #[test]
    fn skip_keychain_policy_decides_without_reading_process_environment() {
        use crate::credentials::{system_credential_access_for, SystemCredentialAccess};

        let skipped = |value: Option<&str>| {
            system_credential_access_for(value, None, false)
                == SystemCredentialAccess::SkippedByEnvironment
        };
        assert!(skipped(Some("1")));
        assert!(skipped(Some("true")));
        assert!(skipped(Some(" YES ")));
        assert!(!skipped(Some("0")));
        assert!(!skipped(Some("")));
        assert!(!skipped(None));
    }

    /// The store must refuse the write rather than reaching `keyring`, which
    /// is what would put an item in the developer's login Keychain.
    #[test]
    fn disabled_keychain_refuses_client_secret_writes() {
        let env = EnvGuard::new(&[FILE_STORE_PATH_ENV, "BURIN_SKIP_KEYCHAIN"]);
        env.set("BURIN_SKIP_KEYCHAIN", "1");

        let dir = tempfile::TempDir::new().unwrap();
        let store = McpClientSecretStore::new(dir.path());
        let error = store
            .set_client_secret("mcp/docs-client-secret", "super-secret")
            .expect_err("a disabled keychain must not accept a write");
        assert!(
            error.to_string().contains("disabled"),
            "unexpected error: {error}"
        );

        assert_eq!(
            store.get_client_secret("mcp/docs-client-secret").unwrap(),
            None,
            "a disabled keychain reports no secret rather than failing the read"
        );
    }
}
