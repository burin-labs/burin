//! The person's GitHub CLI login, held for the one program that uses it.
//!
//! A confined command never reads `~/.config/gh/hosts.yml` or the keychain,
//! so a sandboxed `gh` starts with no login. The host asks its own `gh` for
//! the token instead, outside the sandbox, and Harn hands that value to `gh`
//! alone through a `for_command` grant whose source is the reference
//! `secret://github-cli/token`. This process holds the token in memory for the
//! engine's lifetime and never logs or traces it. Harn writes it to a private
//! `hosts.yml` for each `gh` it spawns and removes that file afterwards, so a
//! crash can leave it until Harn's next sweep.
//!
//! Nothing here runs or answers until three things hold: the linked Harn can
//! carry the grant, the person has allowed it, and this engine's session
//! declared it. With no `gh` in a trusted directory, or a `gh` that is not
//! logged in, there is no token and no grant, so a confined `gh` prints its own
//! sign-in message. The answer and the folder's trust are read again each time
//! `gh` starts, so taking either back holds at once, also in an open chat.

use super::*;
use std::collections::BTreeMap;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

use burin_tui_util::github_cli_login::{self, GithubCliLoginDecision};
use burin_tui_util::localization::Locale;
use harn_vm::secrets::{RotationHandle, SecretBytes, SecretError, SecretMeta};
use harn_vm::security::{GrantAudience, GrantSourceSpec, GrantSpec, LauncherEnvironment};
use zeroize::Zeroizing;

const NAMESPACE: &str = "github-cli";
const KEY: &str = "token";
const PROGRAM: &str = "gh";
pub(crate) const EXPOSED_AS: &str = "GH_TOKEN";
/// `gh auth token` reads a file or the keychain and exits. A host whose `gh`
/// hangs gets no grant rather than a stalled session start.
const TIMEOUT: Duration = Duration::from_secs(3);

/// The first Harn release that gives a granted `gh` this login: read-only
/// subcommands only, spawned directly with its exec paths closed (harn#11010,
/// harn#11027). The end-to-end test in `tests/github_cli_login.rs` runs write
/// invocations through any Harn at or past this version and requires them to
/// get no login, so a release that lacks those changes fails at the repin
/// rather than reaching a person.
const FIRST_HARN_WITH_LOGIN_GRANT: (u64, u64, u64) = (0, 10, 188);

/// Where the host's `gh` may run from. It runs outside the sandbox with the
/// host's environment, so a directory a project can put a file in never counts.
/// A `gh` installed anywhere else gets no login and prints its own sign-in
/// message.
/// Environment that would point `gh` at another account or host. The login this
/// reads is always the person's own for github.com.
const REDIRECTING_ENVIRONMENT: &[&str] = &[
    "GH_CONFIG_DIR",
    "GH_ENTERPRISE_TOKEN",
    "GH_HOST",
    "GH_TOKEN",
    "GITHUB_ENTERPRISE_TOKEN",
    "GITHUB_TOKEN",
];

const TRUSTED_DIRECTORIES: &[&str] = if cfg!(windows) {
    &[r"C:\Program Files\GitHub CLI"]
} else {
    &[
        "/usr/bin",
        "/bin",
        "/usr/local/bin",
        "/opt/homebrew/bin",
        "/opt/local/bin",
        "/home/linuxbrew/.linuxbrew/bin",
        "/snap/bin",
        "/run/current-system/sw/bin",
    ]
};

/// Whether the linked Harn is new enough to carry the login. A `-dev` build
/// comes before its release.
pub fn harn_carries_login_grant() -> bool {
    harn_version_carries_login_grant(harn_vm::bytecode_cache::HARN_VERSION)
}

fn harn_version_carries_login_grant(version: &str) -> bool {
    if version.contains('-') {
        return false;
    }
    let mut parts = version.split('.').map(str::parse::<u64>);
    match (parts.next(), parts.next(), parts.next(), parts.next()) {
        (Some(Ok(major)), Some(Ok(minor)), Some(Ok(patch)), None) => {
            (major, minor, patch) >= FIRST_HARN_WITH_LOGIN_GRANT
        }
        _ => false,
    }
}

type FirstUse = Box<dyn Fn() + Send + Sync>;

/// One engine's view of the host's `gh` login.
pub(crate) struct GithubCliLogin {
    /// The host environment `gh` runs under: the engine's captured launcher,
    /// so the lookup and its `PATH` are the host's, never the sandbox's.
    launcher: LauncherEnvironment,
    project_root: PathBuf,
    extra_trusted_directory: Option<PathBuf>,
    token: OnceLock<Option<Zeroizing<String>>>,
    used: AtomicBool,
    on_first_use: Mutex<Option<FirstUse>>,
    harn_carries_grant: AtomicBool,
    #[cfg(test)]
    assume_allowed: AtomicBool,
    /// Set when this engine's own session declares the grant. Until then the
    /// reference answers nothing, so a client that declares its own grant for
    /// it gets no login.
    declared: AtomicBool,
}

impl GithubCliLogin {
    pub(crate) fn new(
        launcher: LauncherEnvironment,
        project_root: &Path,
        extra_trusted_directory: Option<PathBuf>,
    ) -> Arc<Self> {
        Arc::new(Self {
            launcher,
            project_root: project_root.to_path_buf(),
            extra_trusted_directory,
            token: OnceLock::new(),
            used: AtomicBool::new(false),
            on_first_use: Mutex::new(None),
            harn_carries_grant: AtomicBool::new(harn_carries_login_grant()),
            #[cfg(test)]
            assume_allowed: AtomicBool::new(false),
            declared: AtomicBool::new(false),
        })
    }

    /// Exercise the grant as it behaves once the linked Harn carries it and
    /// the person has allowed it.
    #[cfg(test)]
    pub(crate) fn assume_harn_carries_grant_and_allowed(&self) {
        self.harn_carries_grant.store(true, Ordering::SeqCst);
        self.assume_allowed.store(true, Ordering::SeqCst);
    }

    /// Whether `gh` may have the login now.
    fn allowed(&self) -> bool {
        #[cfg(test)]
        if self.assume_allowed.load(Ordering::SeqCst) {
            return true;
        }
        github_cli_login::load() == Some(GithubCliLoginDecision::Allowed)
            && self.folder_is_trusted()
    }

    pub(crate) fn folder_is_trusted(&self) -> bool {
        !burin_tui_permissions::workspace_is_untrusted_read_only(
            &self.project_root.to_string_lossy(),
        )
    }

    /// Whether to ask the person. Only when a grant could follow: a Harn that
    /// carries it, no saved answer, no `GH_TOKEN` of their own, and a signed-in
    /// `gh` in a trusted directory.
    pub(crate) fn can_be_offered(&self) -> bool {
        self.harn_carries_grant.load(Ordering::SeqCst)
            && github_cli_login::load().is_none()
            && self.host_environment().is_some_and(|environment| {
                !environment
                    .keys()
                    .any(|name| name.eq_ignore_ascii_case(EXPOSED_AS))
                    && environment
                        .get("PATH")
                        .and_then(|path| self.trusted_gh(path))
                        .is_some_and(|gh| is_signed_in(&gh, &environment))
            })
    }

    /// The grant a session carries when the person allowed it and the host's
    /// `gh` is logged in. Asks `gh` once; every later call answers from memory.
    pub(crate) fn grant(&self) -> Option<GrantSpec> {
        if !self.allowed() || !self.harn_carries_grant.load(Ordering::SeqCst) {
            return None;
        }
        self.token()?;
        self.declared.store(true, Ordering::SeqCst);
        Some(GrantSpec {
            name: "burin-github-cli-login".to_string(),
            source: GrantSourceSpec::SecretStore {
                account: NAMESPACE.to_string(),
                key: KEY.to_string(),
            },
            expose_as_env: Some(EXPOSED_AS.to_string()),
            for_command: Some(PROGRAM.to_string()),
            expose_to: GrantAudience::Session,
        })
    }

    /// Send the engine's frames one synthetic notice the first time a spawn
    /// reads the login. It names no value; the apps show it as one quiet
    /// transcript line. Held weakly, so it never keeps the response channel
    /// open past the engine it reports on.
    pub(crate) fn report_first_use_to(
        &self,
        frames: &tokio::sync::mpsc::UnboundedSender<String>,
        locale: Locale,
    ) {
        let frames = frames.downgrade();
        *self
            .on_first_use
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Some(Box::new(move || {
            if let Some(frames) = frames.upgrade() {
                let _ = frames.send(
                    serde_json::json!({
                        "jsonrpc": "2.0",
                        "method": burin_tui_protocol::method::GITHUB_LOGIN_USED,
                        "params": {
                            "text": locale.translate("GitHub access used your gh login"),
                        },
                    })
                    .to_string(),
                );
            }
        }));
    }

    fn host_environment(&self) -> Option<BTreeMap<String, String>> {
        let captured = self
            .launcher
            .launch(
                harn_vm::security::EnvironmentPolicyKind::Inherited,
                Vec::new(),
            )
            .ok()?;
        captured_host_inputs(&captured).ok()
    }

    /// The first `gh` on the host `PATH` among the trusted directories,
    /// skipping any other entry rather than running what it holds.
    fn trusted_gh(&self, path: &str) -> Option<PathBuf> {
        let name = if cfg!(windows) { "gh.exe" } else { PROGRAM };
        let project_root = self.project_root.canonicalize().ok()?;
        std::env::split_paths(path)
            .filter(|directory| {
                TRUSTED_DIRECTORIES
                    .iter()
                    .any(|trusted| directory == Path::new(trusted))
                    || self.extra_trusted_directory.as_deref() == Some(directory.as_path())
            })
            .map(|directory| directory.join(name))
            .find(|candidate| is_executable(candidate))
            .and_then(|gh| gh.canonicalize().ok())
            .filter(|real| {
                !real.starts_with(&project_root)
                    && (self.extra_trusted_directory.is_some()
                        || !shared_write_roots()
                            .iter()
                            .any(|root| real.starts_with(root)))
            })
    }

    fn token(&self) -> Option<&str> {
        self.token
            .get_or_init(|| {
                let environment = self.host_environment()?;
                let program = self.trusted_gh(environment.get("PATH")?)?;
                host_token(&program, &environment)
            })
            .as_deref()
            .map(String::as_str)
    }

    fn answers(&self) -> bool {
        self.declared.load(Ordering::SeqCst) && self.allowed()
    }

    fn read(&self, id: &SecretId) -> std::result::Result<SecretBytes, SecretError> {
        let token = self.answers().then(|| self.token()).flatten();
        let Some(token) = token else {
            return Err(SecretError::NotFound {
                provider: NAMESPACE.into(),
                id: id.clone(),
            });
        };
        let value = SecretBytes::from(token);
        if !self.used.swap(true, Ordering::SeqCst) {
            if let Some(notify) = self
                .on_first_use
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .as_ref()
            {
                notify();
            }
        }
        Ok(value)
    }
}

fn is_login(id: &SecretId) -> bool {
    id.namespace == NAMESPACE && id.name == KEY
}

/// Whether `gh` has an account for github.com. It prints the saved account's
/// name and touches neither the token nor the network.
fn is_signed_in(program: &Path, environment: &BTreeMap<String, String>) -> bool {
    ask_gh(
        program,
        environment,
        &["config", "get", "user", "--host", "github.com"],
    )
    .is_some()
}

fn host_token(program: &Path, environment: &BTreeMap<String, String>) -> Option<Zeroizing<String>> {
    ask_gh(
        program,
        environment,
        &["auth", "token", "--hostname", "github.com"],
    )
}

/// Run the trusted `gh` under the captured host environment, without provider
/// credentials, which it never needs. Gives the one word it prints.
fn ask_gh(
    program: &Path,
    environment: &BTreeMap<String, String>,
    arguments: &[&str],
) -> Option<Zeroizing<String>> {
    let environment = environment.iter().filter(|(name, _)| {
        !burin_tui_util::repo_command::is_provider_credential(name)
            && !burin_tui_util::repo_command::is_secret_payload_env(name)
            && !REDIRECTING_ENVIRONMENT
                .iter()
                .any(|redirecting| name.eq_ignore_ascii_case(redirecting))
    });
    let mut child = burin_tui_util::repo_command::repo_command(program)
        .args(arguments)
        .env_clear()
        .envs(environment)
        .env("GH_PROMPT_DISABLED", "1")
        .env("GH_NO_UPDATE_NOTIFIER", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let deadline = Instant::now() + TIMEOUT;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    };
    let mut stdout = Zeroizing::new(Vec::new());
    std::io::Read::read_to_end(&mut child.stdout.take()?, &mut stdout).ok()?;
    if !status.success() {
        return None;
    }
    let token = std::str::from_utf8(&stdout).ok()?.trim();
    (!token.is_empty() && !token.contains(char::is_whitespace))
        .then(|| Zeroizing::new(token.to_string()))
}

/// Directories any process on this host can put a file in. A trusted-looking
/// entry that resolves into one is not the person's installed `gh`.
fn shared_write_roots() -> Vec<PathBuf> {
    let mut roots = vec![std::env::temp_dir()];
    roots.extend(["/tmp", "/var/tmp", "/dev/shm"].map(PathBuf::from));
    roots
        .into_iter()
        .map(|root| root.canonicalize().unwrap_or(root))
        .collect()
}

#[cfg(unix)]
fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt as _;
    path.metadata()
        .is_ok_and(|metadata| metadata.is_file() && metadata.permissions().mode() & 0o111 != 0)
}

#[cfg(not(unix))]
fn is_executable(path: &Path) -> bool {
    path.is_file()
}

/// Answer the login reference before `inner`, keeping `inner`'s identity.
pub(crate) fn layer(
    inner: Option<SessionProviderCredentials>,
    login: Arc<GithubCliLogin>,
) -> SessionProviderCredentials {
    Arc::new(LoginFirst {
        login,
        inner: inner.unwrap_or_else(|| Arc::new(MemorySecretProvider::new("burin-session"))),
    })
}

struct LoginFirst {
    login: Arc<GithubCliLogin>,
    inner: SessionProviderCredentials,
}

#[async_trait::async_trait]
impl SecretProvider for LoginFirst {
    fn allows_local_cli_reads(&self) -> bool {
        self.inner.allows_local_cli_reads()
    }

    async fn get(&self, id: &SecretId) -> std::result::Result<SecretBytes, SecretError> {
        if is_login(id) {
            return self.login.read(id);
        }
        self.inner.get(id).await
    }

    async fn contains(&self, id: &SecretId) -> std::result::Result<bool, SecretError> {
        if is_login(id) {
            return Ok(self.login.answers() && self.login.token().is_some());
        }
        self.inner.contains(id).await
    }

    async fn put(&self, id: &SecretId, value: SecretBytes) -> std::result::Result<(), SecretError> {
        self.inner.put(id, value).await
    }

    async fn rotate(&self, id: &SecretId) -> std::result::Result<RotationHandle, SecretError> {
        self.inner.rotate(id).await
    }

    async fn list(&self, prefix: &SecretId) -> std::result::Result<Vec<SecretMeta>, SecretError> {
        self.inner.list(prefix).await
    }

    fn namespace(&self) -> &str {
        self.inner.namespace()
    }
    fn supports_versions(&self) -> bool {
        self.inner.supports_versions()
    }
    fn locator(&self, id: &SecretId) -> Option<String> {
        self.inner.locator(id)
    }
    fn kind(&self) -> &str {
        self.inner.kind()
    }
    fn persists_writes(&self) -> bool {
        self.inner.persists_writes()
    }
}

#[cfg(test)]
#[path = "github_cli_tests.rs"]
mod tests;
