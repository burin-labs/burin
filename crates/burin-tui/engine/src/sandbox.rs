//! Loading and validating the user's sandbox configuration.
//!
//! Roots are checked for shell expansion, ambiguity, duplication, and
//! over-broad host paths before they reach the ACP server config.
//!
//! Split out of the former 2563-line `engine/src/lib.rs`.

use super::*;
use serde::Serialize;

use crate::project_sandbox_policy::ProjectPolicyState;

/// Environment override for Burin's local sandbox policy file.
pub const BURIN_SANDBOX_CONFIG_ENV: &str = "BURIN_SANDBOX_CONFIG";

/// Harn's fallback selector. Named here so the receipt and the startup error
/// can quote it exactly. Burin reads it only to report it; the confined
/// default is `OsHardened`, which Harn does not let this selector weaken.
pub const HANDLER_SANDBOX_ENV: &str = "HARN_HANDLER_SANDBOX";

pub(crate) const SANDBOX_CONFIG_FILE: &str = "sandbox.json";
pub(crate) const MAX_SANDBOX_ROOTS: usize = 64;

/// Local, user-visible sandbox configuration applied to each ACP turn.
///
/// The policy is process-only: it can let child processes load toolchains and
/// narrow external SDK/cache paths, but it does not widen Harn file builtins.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SandboxConfig {
    /// Extra child-command destinations from trusted or approved policy.
    pub network_allow: Vec<String>,
    pub process: ProcessSandboxPolicy,
    /// The product profile this run selected, and who selected it.
    pub profile: SandboxProfileChoice,
    pub profile_source: SandboxProfileSource,
    /// Directories outside the workspace the person declared readable, from
    /// the permission policy's `external_roots` (bc#9380). Already validated
    /// and canonical: `burin_tui_permissions` owns that shape.
    ///
    /// The approval policy reads the same list at the workspace boundary;
    /// [`acp_sandbox_config`] projects it into Harn's file builtins and, when
    /// children are confined, the child read roots. Read only on every
    /// surface.
    pub external_read_roots: Vec<String>,
    /// Grant ids the repository's declared policy contributed, for the report.
    pub project_grants: Vec<String>,
    /// `default_for` grant ids a policy turned off (`process.withheld_grants`).
    pub withheld_grants: Vec<String>,
    /// `default_for` grant ids this project's declarations applied.
    pub default_grants: Vec<String>,
    /// Launcher variables a granted row names (its `env`), set to the granted
    /// directory. The engine's launch carries these, so the tool uses the
    /// directory the grant opened rather than an empty sandbox one.
    pub grant_environment: std::collections::BTreeMap<String, String>,
    /// Which repository policy was considered, and whether it was loaded.
    pub project_policy: ProjectPolicyState,
    /// Plain-words notice that Harn dropped the loopback grant because this
    /// host cannot provide it; `None` when the grant was kept or never asked.
    pub loopback_withheld: Option<String>,
}

/// Which product confinement profile a run selects.
///
/// Burin used to hard-code `SandboxProfile::Worktree`, so there was no way to
/// run an agent unconfined short of editing the source. That made "turn the
/// sandbox off" un-runnable as a fallback, and it made the half-measure people
/// reached for instead (`HARN_HANDLER_SANDBOX=off`) look like the real thing
/// while silently keeping path scoping on.
///
/// This is a deliberate, typed, per-run choice. It is never read from a bare
/// environment variable: an ambient value must not be able to unconfine a
/// shipped binary.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum SandboxProfileChoice {
    /// Workspace path scoping plus OS confinement that must actually attach.
    /// The product default, mapped to Harn's `OsHardened`.
    ///
    /// This mapping was rejected once, for a good reason
    /// that no longer holds. `OsHardened` refuses to spawn any child when the
    /// platform mechanism is missing, and back then that refusal arrived one
    /// command at a time: the agent's own verifier came back `spawn_failed`
    /// and the run continued as though a tool were broken. Trading "an ambient
    /// variable can weaken confinement" for "nothing runs, and nobody is told
    /// why" was not an improvement, so the default went back to `Worktree`.
    ///
    /// That objection has since been removed. The engine now asks Harn, once,
    /// before the run starts, whether this host can install the confinement
    /// the policy asks for, and turns a refusal into a startup error naming
    /// the missing mechanism and the way out. The refusal is a sentence at the
    /// top rather than a broken tool in the middle, so the profile that
    /// guarantees confinement can be the default.
    ///
    /// What that guarantee buys: `HARN_HANDLER_SANDBOX` cannot weaken this
    /// profile. Harn honors that selector for `Worktree` and ignores it for
    /// `OsHardened`, so an `off` exported in a shell, a CI wrapper, or an
    /// inherited environment no longer unconfines every child the agent
    /// spawns. Leaving the sandbox is a product choice made through
    /// [`Self::Unrestricted`], where it is named, sourced, and in the receipt.
    #[default]
    Worktree,
    /// A reviewer's authority: the same OS confinement as [`Self::Worktree`].
    ///
    /// The default for `--mode review`, recorded in
    /// `spec/sandbox-profile-mapping.toml` rather than chosen here. Review mode
    /// has no write tool and marks a finding verified only when the model ran
    /// its evidence command, so a child may write the workspace, the temp
    /// roots and the toolchain caches a verifier needs, and nothing else.
    ///
    /// It used to map to `workspace_paths`, which installs no OS mechanism on
    /// a child. A review's `run` tool spawns a shell, and an unconfined shell
    /// wrote into a root the person had granted read only (bc#9380). A tool a
    /// reviewer cannot run under this profile is a defect in the confined
    /// default, fixed there for every mode.
    Review,
    /// No path scoping and no OS confinement. Harn preserves the operator's
    /// `HOME` and `PYTHONUSERBASE` under every profile.
    ///
    /// This is a real escape hatch, not a tuning knob: everything the agent
    /// runs gets the operator's own authority.
    Unrestricted,
}

impl SandboxProfileChoice {
    /// Every product choice Burin can mint, in declaration order.
    ///
    /// Consumers that build a census over the profiles use this rather than
    /// their own list, so a new variant cannot silently shrink a census into
    /// one that measures less than it claims.
    pub const ALL: [Self; 3] = [Self::Worktree, Self::Review, Self::Unrestricted];

    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().replace('_', "-").as_str() {
            "worktree" => Some(Self::Worktree),
            "review" => Some(Self::Review),
            "unrestricted" => Some(Self::Unrestricted),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Worktree => "worktree",
            Self::Review => "review",
            Self::Unrestricted => "unrestricted",
        }
    }

    pub fn confines(self) -> bool {
        !matches!(
            self.effective_harn_profile(),
            harn_vm::orchestration::SandboxProfile::Unrestricted
        )
    }

    /// The exact Harn profile enforced for this product choice.
    pub fn effective_harn_profile(self) -> harn_vm::orchestration::SandboxProfile {
        sandbox_profile_mapping_generated::mapped_harn_profile(self)
    }

    pub fn effective_profile_name(self) -> &'static str {
        self.effective_harn_profile().as_str()
    }
}

/// Where the resolved profile came from.
///
/// Reported beside the profile because "unconfined" is only a safe thing to
/// read in a transcript if you can also see WHO asked for it. A default and an
/// explicit operator flag are the same value and very different facts.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum SandboxProfileSource {
    /// Nobody chose; this is the product default.
    #[default]
    Default,
    /// `--sandbox-profile` on this run.
    CommandLine,
    /// `sandboxProfile` in `~/.burin/config.json`.
    UserConfig,
    /// The mode's own default, from `spec/sandbox-profile-mapping.toml`.
    ///
    /// Distinct from [`Self::Default`] because they answer different questions.
    /// A reader of a review's receipt needs to know the profile came from what
    /// the mode is, not from what the product falls back to, and needs to see
    /// that nobody passed a flag to get it.
    ModeDefault,
}

// ---------------------------------------------------------------------------
// Toolchain read-root registry
// ---------------------------------------------------------------------------
//
// The sandbox never guesses from command text.
//
// Burin used to derive the sandbox's read roots by inspecting the project and
// running toolchain queries (`engine/src/dependency_roots.rs`, deleted with this
// registry). That was a second owner for a policy Harn already owns: Harn
// generates the seatbelt profile and the Landlock ruleset from the
// CapabilityPolicy, and Burin was inferring roots to feed into it. The inferred
// half was a function of which manifest happened to be present and what a
// toolchain reported at that instant, so the read surface was neither auditable
// (no fixed answer to "what may this agent read") nor reproducible across hosts.
//
// This registry is the replacement. It is a fixed table. Nothing in it reads a
// tool call, an argv, a manifest, or a lockfile, and it never executes a
// subprocess. Two hosts with the same installed toolchains get the same read
// surface, and it does not move within a session.
//
// What this did NOT cause: the historical py-smoke `python3 -m pytest` failure.
// Harn previously relocated `PYTHONUSERBASE`, so python never looked at the
// readable `~/.local/lib`. Harn now preserves `HOME` and `PYTHONUSERBASE` under
// every profile. Read roots and that fix remain unrelated in both directions.
//
// It is deliberately NOT the whole read surface. Harn's own presets
// (`SystemRuntime`, `DeveloperToolchains`, `PackageManagerConfig`, `UserTemp`)
// already grant the common toolchain homes; see
// `harn-vm/src/stdlib/sandbox/mod.rs`. These rows are the ecosystems those
// presets miss, and the reason each row exists is the row's `id`.

/// Where a registry row's path is anchored.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReadRootAnchor {
    /// Relative to the user's home directory.
    Home,
    /// An absolute host path.
    Absolute,
    /// The named host environment variable selects one installation directory.
    Environment,
    /// Relative to the user cache directory: `$XDG_CACHE_HOME` when it is
    /// absolute, else `~/.cache`. Grant rows only.
    UserCache,
}

/// A tool a project declares by its own files, which turns on the grants
/// whose row names it in `default_for`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProjectDeclaration {
    /// A `uv.lock`, or a `[tool.uv]` table in `pyproject.toml`.
    Uv,
}

impl ProjectDeclaration {
    /// Whether `project_root` declares this tool. Reads the project's own
    /// manifest files, never a command.
    pub fn declared_by(self, project_root: &Path) -> bool {
        match self {
            Self::Uv => {
                project_root.join("uv.lock").is_file()
                    || burin_tui_durable_file::read_to_string(project_root.join("pyproject.toml"))
                        .ok()
                        .and_then(|raw| raw.parse::<toml::Table>().ok())
                        .and_then(|manifest| manifest.get("tool")?.as_table()?.get("uv").cloned())
                        .is_some_and(|uv| uv.is_table())
            }
        }
    }
}

/// One reviewed read root.
///
/// Rows are read-only on both surfaces: Harn's file builtins and child
/// processes. Nothing here ever becomes a write root.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ToolchainReadRoot {
    /// Stable identifier, reported in the session's sandbox line.
    pub id: &'static str,
    pub anchor: ReadRootAnchor,
    /// Relative path for Home, absolute path for Absolute, or variable name for Environment.
    pub path: &'static str,
}

/// What a named grant opens. Reads need no grant: the always-on rows above
/// cover them, so only write grants exist until a census shows otherwise.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GrantAccess {
    Write,
}

/// A root opened when a sandbox policy names its id in `process.grants`, or,
/// for a row with `default_for`, when the project declares that tool.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GrantRoot {
    pub id: &'static str,
    pub anchor: ReadRootAnchor,
    pub path: &'static str,
    pub access: GrantAccess,
    /// A launcher variable that names the directory instead when it holds an
    /// absolute path. A granted row's launch carries it set to the granted
    /// directory, so the tool uses that directory rather than a sandbox one.
    pub env: Option<&'static str>,
    /// The project declaration that applies this grant without naming it.
    pub default_for: Option<ProjectDeclaration>,
}

#[path = "toolchain_read_roots.generated.rs"]
mod toolchain_read_roots_generated;

#[path = "sandbox_git_metadata.rs"]
mod git_metadata;
#[path = "sandbox_profile_mapping.generated.rs"]
mod sandbox_profile_mapping_generated;

pub use toolchain_read_roots_generated::{
    GRANT_ROOTS, TOOLCHAIN_READ_ROOTS, TOOLCHAIN_READ_ROOT_REGISTRY_VERSION,
};

/// Environment variable naming a repository's declared sandbox grants.
///
/// Smart Ship sets it to the policy read from the base branch, never the pull
/// request's own copy, so a change cannot widen the grants it is judged under.
pub const BURIN_PROJECT_SANDBOX_CONFIG_ENV: &str = "BURIN_PROJECT_SANDBOX_CONFIG";

/// Hard cap, so the table can never flood a seatbelt profile or a Landlock
/// ruleset even if it grows carelessly.
pub(crate) const MAX_TOOLCHAIN_READ_ROOTS: usize = 24;

/// Resolve the registry against this host.
///
/// A row that does not exist on this host contributes nothing, exactly as a
/// missing toolchain did before. Only declared host environment variables and
/// directory existence affect resolution; no command runs and no tool call is inspected.
pub(crate) fn toolchain_read_roots() -> Vec<String> {
    let home =
        burin_tui_util::paths::home_dir().map(|home| std::fs::canonicalize(&home).unwrap_or(home));
    let mut roots: Vec<String> = Vec::new();
    for row in TOOLCHAIN_READ_ROOTS {
        let Some(normalized) = resolve_toolchain_read_root(row, home.as_deref()) else {
            continue;
        };
        let normalized = normalized.to_string_lossy().into_owned();
        if !roots.contains(&normalized) {
            roots.push(normalized);
        }
        if roots.len() >= MAX_TOOLCHAIN_READ_ROOTS {
            break;
        }
    }
    roots
}

fn resolve_toolchain_read_root(row: &ToolchainReadRoot, home: Option<&Path>) -> Option<PathBuf> {
    let candidate = match row.anchor {
        ReadRootAnchor::Home => home?.join(row.path),
        ReadRootAnchor::Absolute => PathBuf::from(row.path),
        ReadRootAnchor::Environment => {
            let path = PathBuf::from(std::env::var_os(row.path)?);
            if !path.is_absolute() {
                return None;
            }
            path
        }
        ReadRootAnchor::UserCache => user_cache_dir(home)?.join(row.path),
    };
    if !candidate.is_dir() {
        return None;
    }
    let normalized = std::fs::canonicalize(candidate).ok()?;
    if row.anchor == ReadRootAnchor::Environment
        && (normalized.parent().is_none() || home.is_some_and(|home| home.starts_with(&normalized)))
    {
        return None;
    }
    Some(normalized)
}

/// The user cache directory the way XDG tools (uv among them, on macOS too)
/// find it: `$XDG_CACHE_HOME` when it is absolute, else `~/.cache`.
pub(crate) fn user_cache_dir(home: Option<&Path>) -> Option<PathBuf> {
    std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| Some(home?.join(".cache")))
}

#[derive(Debug, Deserialize)]
pub(crate) struct UserSandboxConfig {
    #[serde(default)]
    process: UserProcessSandboxPolicy,
    /// SHA-256 digests of repository `.burin/sandbox.json` files the person
    /// approved; see `project_sandbox_policy`.
    #[serde(default)]
    approved_project_policies: Vec<String>,
}

#[derive(Debug, Default, Deserialize)]
pub(crate) struct UserProcessSandboxPolicy {
    #[serde(default)]
    network_allow: Vec<String>,
    #[serde(default)]
    presets: Option<Vec<ProcessSandboxPreset>>,
    #[serde(default)]
    read_roots: Vec<String>,
    #[serde(default)]
    write_roots: Vec<String>,
    #[serde(default)]
    allow_tcp_loopback: bool,
    #[serde(default)]
    netns_launcher_path: Option<String>,
    /// Ids of `[[grant]]` rows in `spec/toolchain-read-roots.toml`.
    #[serde(default)]
    grants: Vec<String>,
    /// Ids of `default_for` grant rows this policy turns off.
    #[serde(default)]
    withheld_grants: Vec<String>,
}

impl From<UserProcessSandboxPolicy> for ProcessSandboxPolicy {
    fn from(policy: UserProcessSandboxPolicy) -> Self {
        // `..Default::default()` is load-bearing, not decoration. Every field
        // Burin names is named here, so the update looks redundant against the
        // pinned Harn and clippy says so; it is what lets this same source
        // compile against a Harn that has ADDED a process-sandbox grant.
        // Without it, a Harn release that adds one public field fails this
        // literal with E0063 and there is no assignment that satisfies both the
        // old pin and the new one, so the repin cannot be staged: the pre-tag
        // consumer gate refuses the candidate before Burin can adapt. That is
        // exactly how the v0.10.134 candidate blocked its own release
        // (harn#8363). An absent grant is empty, which is the same authority
        // Burin asks for today.
        #[allow(clippy::needless_update)]
        Self {
            presets: policy.presets,
            read_roots: policy.read_roots,
            write_roots: policy.write_roots,
            // harn#7594 adds a host-additive read denylist. The user's policy
            // names none; `acp_sandbox_config` adds Burin's own credential
            // files on top of harn's defaults, and a host may only ADD to
            // them, never subtract.
            read_deny_roots: Vec::new(),
            allow_tcp_loopback: policy.allow_tcp_loopback,
            netns_launcher_path: policy.netns_launcher_path,
            ..Default::default()
        }
    }
}

/// The policy in force, as `burin.sandbox_policy.v1`.
///
/// Reports the POLICY, not an inferred root list. The read posture is named
/// (`presets-plus-static-registry`), the registry that produced the extra read
/// roots is named and versioned, and the write roots are listed because they
/// are the boundary that actually confines the agent. Registry row ids are
/// reported rather than resolved paths: a reader needs to know which rule
/// applied, and a home directory is not evidence.
///
/// Enforcement itself is Harn's (`harn-vm/src/stdlib/sandbox/`): seatbelt on
/// macOS, Landlock plus seccomp on Linux, and none on Windows. The effective
/// profile below is the typed Harn policy Burin installs: each child is
/// confined or its spawn fails closed.
pub fn sandbox_policy_report(config: &SandboxConfig) -> serde_json::Value {
    let granted: Vec<&str> = {
        let home = burin_tui_util::paths::home_dir()
            .map(|home| std::fs::canonicalize(&home).unwrap_or(home));
        TOOLCHAIN_READ_ROOTS
            .iter()
            .filter(|row| resolve_toolchain_read_root(row, home.as_deref()).is_some())
            .map(|row| row.id)
            .collect()
    };
    let (read, write, network) = if config.profile.confines() {
        let child_network_allow = crate::child_network::allowlist(true, &config.network_allow);
        let proxy_requested = child_network_allow.is_some();
        (
            serde_json::json!({
                "posture": "presets-plus-static-registry",
                "registry_version": TOOLCHAIN_READ_ROOT_REGISTRY_VERSION,
                "registry_rows_declared": TOOLCHAIN_READ_ROOTS.len(),
                "registry_rows_present_on_host": granted,
                "presets": config.process.effective_presets()
                    .iter()
                    .map(|preset| serde_json::to_value(preset).unwrap_or(serde_json::Value::Null))
                    .collect::<Vec<_>>(),
                "user_config_read_roots": config.process.read_roots.len(),
                "external_read_roots": config.external_read_roots.clone(),
                "derived_from_command_text": false,
            }),
            serde_json::json!({
                "posture": "workspace-plus-configured-roots",
                "user_config_write_roots": config.process.write_roots.clone(),
                "project_grants": config.project_grants.clone(),
                "default_grants": config.default_grants.clone(),
                "withheld_grants": config.withheld_grants.clone(),
                "grant_environment": config.grant_environment.keys().collect::<Vec<_>>(),
                "project_policy": config.project_policy.report(),
            }),
            serde_json::json!({
                "posture": if proxy_requested { "proxy-allowlist" } else { "mode-governed" },
                "child_proxy_requested": proxy_requested,
                "child_network_allow": child_network_allow,
                "confinement_evidence": "requested_policy",
                "allow_tcp_loopback": config.process.allow_tcp_loopback,
                "loopback_withheld": config.loopback_withheld.clone(),
            }),
        )
    } else {
        let unrestricted = serde_json::json!({ "posture": "operator-authority" });
        (
            serde_json::json!({
                "posture": "operator-authority",
                "external_read_roots": config.external_read_roots.clone(),
            }),
            unrestricted.clone(),
            unrestricted,
        )
    };
    serde_json::json!({
        "schema": "burin.sandbox_policy.v1",
        // Keep the product selection and Harn enforcement distinct. The
        // selection is Burin vocabulary; the resolved name is the typed Harn
        // profile Burin handed the runtime, so a reader can tell the two apart
        // without knowing this mapping.
        "profile": {
            "selected": config.profile.as_str(),
            "resolved": config.profile.effective_profile_name(),
            "effective": config.profile.effective_profile_name(),
            "source": serde_json::to_value(config.profile_source)
                .unwrap_or(serde_json::Value::Null),
            // WHAT BURIN ASKED FOR. Every value in this block is derived from
            // the requested profile, and nothing here reads back what the
            // runtime enforced.
            //
            // This comment used to claim the opposite: that `enforced` was "a
            // claim about this run rather than about an intention". That was
            // true of the confining direction and false of the other one, and
            // the false half cost real time. bc#8365 recorded a run whose
            // receipt said `disabled` while the OS sandbox refused its child
            // processes, and two lanes read the receipt as a measurement and
            // concluded the profile worked. It is a request.
            //
            // The value is unchanged so no reader has to be updated;
            // `confinement_evidence` beside it is what says how much the value
            // is worth. A receipt that reads the enforced state back would say
            // `observed` here, and nothing does yet.
            "confinement": if config.profile.confines() { "enforced" } else { "disabled" },
            "confinement_evidence": "requested_profile",
            // Which platform mechanism this build would install. A receipt
            // that names only the posture cannot tell a later reader whether
            // the run was on a host with a backend at all.
            "backend": harn_vm::process_sandbox::active_backend_name(),
            // An ambient selector that did not get to decide anything. A
            // reader who finds `HARN_HANDLER_SANDBOX=off` in the environment
            // of a confined run needs the record to say the run ignored it,
            // rather than being left to wonder which one won.
            "ambient_selector": ambient_selector_report(
                config,
                std::env::var(HANDLER_SANDBOX_ENV).ok().as_deref(),
            ),
        },
        "read": read,
        "write": write,
        "network": network,
    })
}

/// Report the ambient `HARN_HANDLER_SANDBOX`, and whether it applied.
///
/// Read for the record and never for the decision. Harn owns this selector;
/// Burin's only interest is that a person reading a receipt can see the value
/// that was in the environment and see, in the same place, that it did not
/// change the outcome. `applied` is false under the confined default because
/// Harn ignores the selector for `OsHardened`, and false under the
/// unrestricted profile because there is no confinement for it to weaken.
fn ambient_selector_report(config: &SandboxConfig, ambient: Option<&str>) -> serde_json::Value {
    match ambient {
        Some(value) => serde_json::json!({
            "variable": HANDLER_SANDBOX_ENV,
            "value": value,
            "applied": false,
            "reason": if config.profile.confines() {
                "the confined profile requires the mechanism, so the selector cannot weaken it"
            } else {
                "the run is unconfined by product choice, so there is nothing to weaken"
            },
        }),
        None => serde_json::Value::Null,
    }
}

/// The profile names an operator may pass, for the two error messages that
/// enumerate them. Derived from [`SandboxProfileChoice::ALL`] so a new variant
/// cannot leave the messages describing a vocabulary that no longer exists.
fn spellable_profile_names() -> String {
    SandboxProfileChoice::ALL
        .iter()
        .map(|choice| format!("`{}`", choice.as_str()))
        .collect::<Vec<_>>()
        .join(", ")
}

/// Resolve the confinement profile from the places allowed to choose it.
///
/// Precedence is command line, then user config, then the mode's own default
/// from `spec/sandbox-profile-mapping.toml`, then the product default.
/// An unparseable value is NOT silently treated as the default: it returns an
/// error, because the failure mode of guessing here is running unconfined when
/// the operator thought they were confined, or the reverse.
///
/// `mode` is the agent mode word this run was started with, or `""` for a
/// surface that has no modes. The mapping is the only thing that decides what a
/// mode resolves to; this function does not know which modes exist.
pub fn resolve_sandbox_profile_for_mode(
    cli: Option<&str>,
    user_config: Option<&str>,
    mode: &str,
) -> Result<(SandboxProfileChoice, SandboxProfileSource)> {
    if let Some(raw) = cli.map(str::trim).filter(|value| !value.is_empty()) {
        let choice = SandboxProfileChoice::parse(raw).ok_or_else(|| {
            anyhow!(
                "--sandbox-profile must be one of {}; received an unsupported value",
                spellable_profile_names()
            )
        })?;
        return Ok((choice, SandboxProfileSource::CommandLine));
    }
    if let Some(raw) = user_config.map(str::trim) {
        let choice = SandboxProfileChoice::parse(raw).ok_or_else(|| {
            anyhow!(
                "config.json `sandboxProfile` must be one of {}; received an unsupported string",
                spellable_profile_names()
            )
        })?;
        return Ok((choice, SandboxProfileSource::UserConfig));
    }
    if let Some(choice) = sandbox_profile_mapping_generated::default_profile_choice_for_mode(mode) {
        return Ok((choice, SandboxProfileSource::ModeDefault));
    }
    Ok((
        SandboxProfileChoice::default(),
        SandboxProfileSource::Default,
    ))
}

/// [`resolve_sandbox_profile_for_mode`] for a caller with no mode word.
pub fn resolve_sandbox_profile(
    cli: Option<&str>,
    user_config: Option<&str>,
) -> Result<(SandboxProfileChoice, SandboxProfileSource)> {
    resolve_sandbox_profile_for_mode(cli, user_config, "")
}

/// Resolve a persisted setting without letting a non-string value erase the
/// rest of the session subtree or fall through to the confined default.
pub fn resolve_sandbox_profile_setting(
    cli: Option<&str>,
    user_config: Option<&burin_tui_util::session_config::SandboxProfileSetting>,
) -> Result<(SandboxProfileChoice, SandboxProfileSource)> {
    resolve_sandbox_profile_setting_for_mode(cli, user_config, "")
}

/// [`resolve_sandbox_profile_setting`] with the run's agent mode, so a mode
/// that owns a default in the mapping reaches it without an operator flag.
pub fn resolve_sandbox_profile_setting_for_mode(
    cli: Option<&str>,
    user_config: Option<&burin_tui_util::session_config::SandboxProfileSetting>,
    mode: &str,
) -> Result<(SandboxProfileChoice, SandboxProfileSource)> {
    match user_config {
        Some(burin_tui_util::session_config::SandboxProfileSetting::Text(value)) => {
            resolve_sandbox_profile_for_mode(cli, Some(value), mode)
        }
        Some(burin_tui_util::session_config::SandboxProfileSetting::Unknown(value)) => {
            if cli.map(str::trim).is_some_and(|value| !value.is_empty()) {
                return resolve_sandbox_profile_for_mode(cli, None, mode);
            }
            Err(anyhow!(
                "config.json `sandboxProfile` must be a string containing one of {}; received JSON type {}",
                spellable_profile_names(),
                burin_tui_util::session_config::SandboxProfileSetting::Unknown(value.clone())
                    .value_kind()
            ))
        }
        None => resolve_sandbox_profile_for_mode(cli, None, mode),
    }
}

pub fn default_sandbox_config_path() -> Option<PathBuf> {
    burin_tui_util::paths::config_dir().map(|dir| dir.join(SANDBOX_CONFIG_FILE))
}

/// Who wrote a sandbox policy file, which bounds what it may grant.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum SandboxPolicyScope {
    /// The person's own `~/.burin/sandbox.json`: raw roots and presets allowed.
    User,
    /// A repository's `.burin/sandbox.json`: loopback and registry ids only.
    Project,
}

pub fn load_sandbox_config(path: &Path) -> Result<SandboxConfig> {
    let policy = load_scoped_process_policy(path, SandboxPolicyScope::User)?;
    Ok(SandboxConfig {
        process: policy.process,
        network_allow: policy.network_allow,
        withheld_grants: policy.withheld_grants,
        ..SandboxConfig::default()
    })
}

/// One decoded policy file.
#[derive(Debug)]
pub(crate) struct ScopedPolicy {
    pub process: ProcessSandboxPolicy,
    pub network_allow: Vec<String>,
    /// The `process.grants` ids it named.
    pub grants: Vec<String>,
    /// The `process.withheld_grants` ids it named.
    pub withheld_grants: Vec<String>,
    /// Project policy digests the person approved; always empty for a project file.
    pub approved_project_policies: Vec<String>,
}

#[path = "sandbox_policy_declaration.rs"]
mod policy_declaration;
pub(crate) use policy_declaration::{
    apply_default_grants, load_scoped_process_policy, parse_policy_declaration,
    parse_scoped_process_policy, PolicyDeclaration,
};

pub(crate) use crate::project_sandbox_policy::load_sandbox_config_from_process;

/// The person's own policy and the project policy digests it approved.
pub(crate) fn load_user_sandbox_config_from_process() -> Result<(SandboxConfig, Vec<String>)> {
    let path = if let Some(path) = sandbox_config_env_path() {
        if !path.exists() {
            return Err(anyhow!(
                "{} points to {}, but that file does not exist",
                BURIN_SANDBOX_CONFIG_ENV,
                path.display()
            ));
        }
        path
    } else {
        match default_sandbox_config_path() {
            Some(path) if path.exists() => path,
            _ => return Ok((SandboxConfig::default(), Vec::new())),
        }
    };
    let policy = load_scoped_process_policy(&path, SandboxPolicyScope::User)?;
    Ok((
        SandboxConfig {
            process: policy.process,
            network_allow: policy.network_allow,
            withheld_grants: policy.withheld_grants,
            ..SandboxConfig::default()
        },
        policy.approved_project_policies,
    ))
}

pub(crate) fn sandbox_config_env_path() -> Option<PathBuf> {
    sandbox_config_path_from(std::env::var_os(BURIN_SANDBOX_CONFIG_ENV).as_deref())
}

/// The sandbox-config selection as a pure function of the one variable that is
/// allowed to make it.
///
/// An audit of the test-only security overrides deliberately
/// left this one ungated. Unlike the credential, secret-store, permission, and
/// hooks path overrides, `BURIN_SANDBOX_CONFIG` is *not* test-only: the eval
/// harness sets it on the production path
/// (`scripts/lib/run-eval/helper-sandbox.harn`) to hand each solve its
/// process-only shim read root, and `crates/burin-tui/ENV.md` documents it as a
/// user-facing configuration override alongside `~/.burin/sandbox.json`. Putting
/// it behind `BURIN_TESTING` would silently drop that grant from every release
/// eval lane.
///
/// What the audit does pin is the shape that audit was about: the selection
/// reads this key and only this key, so no ambient non-Burin variable — and not
/// `BURIN_TESTING` either — can point a shipped binary at a sandbox policy file.
pub(crate) fn sandbox_config_path_from(raw: Option<&std::ffi::OsStr>) -> Option<PathBuf> {
    let raw = raw?;
    if raw.is_empty() {
        None
    } else {
        Some(PathBuf::from(raw))
    }
}

pub(crate) fn validate_process_sandbox_policy(policy: &ProcessSandboxPolicy) -> Result<()> {
    if let Some(presets) = policy.presets.as_ref() {
        let mut seen = BTreeSet::new();
        for preset in presets {
            if !seen.insert(*preset) {
                return Err(anyhow!(
                    "sandbox.process.presets contains duplicate entries"
                ));
            }
        }
    }
    validate_sandbox_roots("sandbox.process.read_roots", &policy.read_roots)?;
    validate_sandbox_roots("sandbox.process.write_roots", &policy.write_roots)?;
    Ok(())
}

pub(crate) fn validate_sandbox_roots(label: &str, roots: &[String]) -> Result<()> {
    if roots.len() > MAX_SANDBOX_ROOTS {
        return Err(anyhow!("{label} is limited to {MAX_SANDBOX_ROOTS} entries"));
    }
    let mut seen = BTreeSet::new();
    for root in roots {
        validate_sandbox_root(label, root)?;
        if !seen.insert(root.as_str()) {
            return Err(anyhow!("{label} contains duplicate entries"));
        }
    }
    Ok(())
}

// The root checks are shared with the permission policy's `external_roots`,
// so both documents refuse the same shapes. One owner, re-exported here for
// the existing call sites.
#[cfg(test)]
pub(crate) use burin_tui_util::sandbox_roots::looks_absolute;
pub(crate) use burin_tui_util::sandbox_roots::validate_sandbox_root;

/// What Harn said when asked to prepare a confined child under this run's
/// resolved policy.
///
/// This is a measurement, not a model. Burin does not parse
/// `HARN_HANDLER_SANDBOX` and does not carry its own table of which platform
/// mechanism exists where; both belong to Harn, and a second copy in Burin
/// would drift the moment Harn gains a backend or changes a selector name.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SandboxPreflight {
    /// Harn built a spawn under the resolved policy. Note what this does NOT
    /// prove: under a warn-level fallback Harn prepares successfully while
    /// skipping an unavailable mechanism, so `Prepared` means "the run may
    /// start", not "the OS confined it".
    Prepared,
    /// Harn refused. The run asked for confinement this host cannot install.
    /// `reason` is Harn's own text; `cause` is read from its typed fields.
    Refused {
        reason: String,
        cause: SandboxRefusalCause,
    },
    /// The availability check could not run. This is no measurement of the
    /// host's confinement support and cannot authorize a sandbox opt-out.
    Unmeasured { reason: String },
}

/// Ask Harn whether this host can prepare confinement in a private workspace.
/// Launches check their selected project during engine construction instead.
///
/// # Why this exists
///
/// Harn decides mechanism availability per spawn, inside the agent's `run`
/// tool. On a host that cannot confine, a run that requires confinement
/// therefore fails one command at a time, each with a `spawn_failed` the model
/// sees as a broken tool rather than a host that cannot host it. burin-code
/// #7496 landed exactly that: the trusted verifier came back `spawn_failed`
/// with "Linux Landlock is not available", and the agent kept going.
///
/// # Why it asks rather than checks
///
/// The obvious implementation is `harn_vm::process_sandbox::
/// active_backend_available()`. That function returns an unconditional `true`
/// on Linux — the backend is "available" because seccomp is, while Landlock,
/// the half that actually refuses the spawn, is probed separately at
/// preparation time. A gate built on it would read green on precisely the host
/// class it exists to catch. So this asks the production preparation path for
/// a real answer instead of reading a flag.
///
/// # No child is started
///
/// No child is forked. Both backends decide availability inside
/// `prepare_std_command`, before any fork: Linux checks the Landlock ABI,
/// macOS checks for `sandbox-exec`. `std_command_for` is the same entry point
/// every agent `run` goes through, so this is the production decision rather
/// than a re-derivation of it.
pub fn preflight_sandbox(config: &SandboxConfig) -> SandboxPreflight {
    preflight_sandbox_with_root(config, tempfile::tempdir)
}

fn preflight_sandbox_with_root(
    config: &SandboxConfig,
    create_root: impl FnOnce() -> std::io::Result<tempfile::TempDir>,
) -> SandboxPreflight {
    // This host-capability probe has no selected workspace. A private root
    // prevents Harn's empty-root fallback from accidentally testing the shell's
    // directory, which may be the home directory and cannot hold Linux's
    // credential read denials. Actual launches use their selected project.
    let root = match create_root() {
        Ok(root) => root,
        Err(error) => {
            return SandboxPreflight::Unmeasured {
                reason: format!("could not create a private sandbox probe root: {error}"),
            }
        }
    };
    preflight_sandbox_for_project(config, root.path())
}

pub(crate) fn preflight_sandbox_for_project(
    config: &SandboxConfig,
    project_root: &Path,
) -> SandboxPreflight {
    preflight_sandbox_for_program(config, project_root, std::env::current_exe())
}

fn preflight_sandbox_for_program(
    config: &SandboxConfig,
    project_root: &Path,
    program: std::io::Result<PathBuf>,
) -> SandboxPreflight {
    let program = match program {
        Ok(program) => program.to_string_lossy().into_owned(),
        Err(error) => {
            return SandboxPreflight::Unmeasured {
                reason: format!("could not resolve the sandbox probe executable: {error}"),
            }
        }
    };
    let resolved = acp_sandbox_config(config.clone(), &[], project_root);
    let policy = harn_vm::orchestration::CapabilityPolicy {
        workspace_roots: vec![project_root.to_string_lossy().into_owned()],
        read_only_roots: resolved.read_only_roots,
        sandbox_profile: config.profile.effective_harn_profile(),
        // See `run_authority`: `.into()` absorbs Harn's choice of how to store
        // the policy, which has already changed once under a stack-frame budget.
        #[allow(clippy::useless_conversion)]
        process_sandbox: resolved.process.into(),
        ..harn_vm::orchestration::CapabilityPolicy::default()
    };
    // `current_exe` is a path that exists on every platform this ships to, so
    // a backend that stats the program cannot turn a healthy host into a
    // refusal. Nothing is executed.
    let _scope = ExecutionPolicyScope::push(policy);
    match harn_vm::process_sandbox::std_command_for(&program, &[]) {
        Ok(_) => SandboxPreflight::Prepared,
        Err(error) => SandboxPreflight::Refused {
            reason: error.to_string(),
            cause: SandboxRefusalCause::from_vm_error(&error),
        },
    }
}

/// Apply Harn's loopback rule to the resolved policy, so the receipt and every
/// report show the grant the run actually has. Harn owns the rule: it drops the
/// one grant a host cannot render and keeps every other confinement. This only
/// asks it once at the seam where the policy is resolved and records the notice.
pub(crate) fn withhold_unsupported_loopback(config: &mut SandboxConfig) {
    if !config.profile.confines() {
        return;
    }
    config.loopback_withheld =
        harn_vm::process_sandbox::withhold_unsupported_loopback(&mut config.process)
            .map(|unavailable| unavailable.notice());
}

/// One line for `/doctor`: whether this host can give a confined command
/// loopback networking, from Harn's own answer.
pub fn loopback_status_line() -> String {
    let Ok(config) = load_sandbox_config_from_process(None) else {
        return "Loopback networking: unknown (the sandbox config could not be read)".to_string();
    };
    match harn_vm::process_sandbox::loopback_support(&config.process) {
        harn_vm::process_sandbox::LoopbackSupport::Supported { .. } => {
            "Loopback networking: available".to_string()
        }
        harn_vm::process_sandbox::LoopbackSupport::Unavailable(unavailable) => {
            format!("Loopback networking: unavailable. {}", unavailable.notice())
        }
    }
}

/// Pops the pushed execution policy on every exit path, including a panic
/// inside Harn's preparation. A leaked policy would silently apply to whatever
/// ran next on this thread.
struct ExecutionPolicyScope;

impl ExecutionPolicyScope {
    fn push(policy: harn_vm::orchestration::CapabilityPolicy) -> Self {
        harn_vm::orchestration::push_execution_policy(policy);
        Self
    }
}

impl Drop for ExecutionPolicyScope {
    fn drop(&mut self) {
        harn_vm::orchestration::pop_execution_policy();
    }
}

/// Turn Harn's refusal into a startup error a person can act on.
///
/// Harn's text names the mechanism and the escape hatches. This adds what Harn
/// cannot know: which product profile asked for confinement, who selected it,
/// and which backend this build would have used.
pub fn unsatisfiable_confinement_error(
    config: &SandboxConfig,
    reason: &str,
    cause: SandboxRefusalCause,
) -> anyhow::Error {
    let explanation = cause
        .explanation()
        .map(|text| format!("\n\n{text}"))
        .unwrap_or_default();
    let reason = reason.trim_end().trim_end_matches('.');
    anyhow!(
        "The run did not start. This machine cannot provide the sandbox that Burin runs the \
         agent's commands in, and {}.{explanation}\n\nTo run without the sandbox, choose that deliberately: \
         pass `--sandbox-profile unrestricted`, or set `sandboxProfile` to `unrestricted` in \
         config.json. Every command the agent runs will then have the same access to this \
         machine that you do.\n\nSetting {} does not turn the sandbox off and will not start \
         this run.\n\nDetails: {reason}. Cause `{}`, sandbox profile `{}`, platform backend `{}`.",
        match config.profile_source {
            SandboxProfileSource::Default => "the sandbox is on by default",
            SandboxProfileSource::CommandLine => "`--sandbox-profile` asked for it",
            SandboxProfileSource::UserConfig => "config.json asks for it",
            SandboxProfileSource::ModeDefault => "this mode's own sandbox default asked for it",
        },
        HANDLER_SANDBOX_ENV,
        cause.as_str(),
        config.profile.as_str(),
        harn_vm::process_sandbox::active_backend_name(),
    )
}

/// Declare, for a test harness, which sandbox profile this host can actually
/// run under, by writing the product opt-in into `home` when it cannot confine.
///
/// # Why this lives in the product crate
///
/// It is a policy question with one right answer, and two callers need it: the
/// helper that provisions the hermetic home for subprocess tests, and the
/// in-crate tests that build an engine directly. A copy in each place would be
/// two owners of "when may a test run unconfined", which is the shape this
/// module exists to avoid. So the seam that owns the confinement decision
/// answers this one too.
///
/// Returns whether the opt-in was written. On a host that can confine, nothing
/// is written and the caller's tests keep running confined, which is the point:
/// a blanket opt-out would delete that coverage on every developer machine to
/// satisfy one runner. The degradation is announced rather than inferred, so a
/// run whose log carries no such line was confined.
pub fn declare_sandbox_profile_for_host(home: &Path) -> bool {
    declare_test_profile(home, preflight_sandbox(&SandboxConfig::default()))
}

fn test_host_requires_opt_out(preflight: SandboxPreflight) -> bool {
    match preflight {
        SandboxPreflight::Prepared => false,
        SandboxPreflight::Refused { .. } => true,
        SandboxPreflight::Unmeasured { reason } => {
            panic!("test sandbox availability was not measured: {reason}")
        }
    }
}

fn declare_test_profile(home: &Path, preflight: SandboxPreflight) -> bool {
    if !test_host_requires_opt_out(preflight) {
        return false;
    }
    let config_path = home.join("config.json");
    let existing = burin_tui_durable_file::read_to_string(&config_path).ok();
    let Some(merged) = test_session_config_with_opt_in(existing.as_deref()) else {
        return false;
    };
    eprintln!(
        "[sandbox] this host cannot install OS confinement, so the test home declares \
         `sandboxProfile: unrestricted`; these tests run unconfined here and confined on a host \
         with a backend"
    );
    if let Some(parent) = config_path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    std::fs::write(&config_path, merged).expect("write test session config");
    true
}

/// Leave the sandbox on a host that cannot install one, for a test that builds
/// its `SandboxConfig` directly. Returns whether the profile was relaxed.
///
/// The confined default is requested UNCONDITIONALLY by `acp_sandbox_config`,
/// including from `EngineConfig::default()`, and `OsHardened` refuses to spawn
/// any child where the OS mechanism is missing. A test that spawns a child to
/// observe something else entirely — a parse-regression contract, a toolchain
/// probe — then sees no child, no output, and an empty result, which reads as
/// the product failing rather than as the host lacking a backend.
///
/// Sibling of [`declare_sandbox_profile_for_host`]: that one owns the answer for
/// a spawned binary reading a config file, this one for an in-process config.
/// Both ask the engine the same question, and neither relaxes anything on a host
/// that CAN confine.
pub fn relax_sandbox_profile_for_host(sandbox: &mut SandboxConfig) -> bool {
    let preflight = preflight_sandbox(sandbox);
    relax_test_profile(sandbox, preflight)
}

fn relax_test_profile(sandbox: &mut SandboxConfig, preflight: SandboxPreflight) -> bool {
    if !test_host_requires_opt_out(preflight) {
        return false;
    }
    eprintln!(
        "[sandbox] this host cannot install OS confinement, so this test runs its child \
         processes unconfined; it runs them confined on a host with a backend"
    );
    sandbox.profile = SandboxProfileChoice::Unrestricted;
    true
}

/// The session config that carries the unconfined opt-in, given whatever was
/// already on disk. `None` means "leave the file alone".
///
/// Split from [`declare_sandbox_profile_for_host`] so the merge policy is
/// testable on a host that CAN confine, where that function returns before ever
/// reaching this. The bug this shape exists to prevent was invisible on every
/// developer machine for exactly that reason.
///
/// It MERGES rather than bailing on an existing file. Bailing made the helper's
/// guarantee depend on call order: a test that wrote its own `config.json`
/// first — for an accessibility mode or a connected-service choice, nothing to
/// do with the sandbox — silently lost the opt-in, and its binary then refused
/// to start on the one host that cannot confine.
pub fn test_session_config_with_opt_in(existing: Option<&str>) -> Option<String> {
    let mut config = existing
        .and_then(|raw| serde_json::from_str::<serde_json::Value>(raw).ok())
        .filter(serde_json::Value::is_object)
        .unwrap_or_else(|| serde_json::json!({}));
    // An explicit declaration wins. A test that deliberately pins a profile is
    // asking a question about confinement, and this must not answer it for them.
    if config
        .pointer("/tui/session/sandboxProfile")
        .and_then(serde_json::Value::as_str)
        .is_some()
    {
        return None;
    }
    config["tui"]["session"]["sandboxProfile"] = serde_json::json!("unrestricted");
    Some(serde_json::to_string(&config).expect("serialize test session config"))
}

/// Read authority for the personal files selected by Harn's guidance resolver.
/// Canonicalize individual files so shared guidance symlinks work without
/// exposing the surrounding agent configuration or credential directories.
/// Does this resolved profile leave the operator's own authority over paths
/// outside the workspace intact?
///
/// THE one answer to that question. Three surfaces need it and they must not
/// disagree: the sandbox config grants the filesystem root as a read root, the
/// headless agent turn sets `HostConfig::external_path_authority`, and the
/// interactive TUI sets the same field before it builds its responder. bc#8443
/// landed the first two and left the third at the struct default, so
/// `--sandbox-profile unrestricted` in the interactive app widened the sandbox
/// and left the approval policy refusing — the same split the fix existed to
/// close, on the other entry point.
pub fn external_path_authority(profile: SandboxProfileChoice) -> bool {
    !profile.confines()
}

/// The root that expresses "the operator's own authority" to Harn's file
/// builtins.
///
/// A separate function because it is a decision, not a constant: the answer is
/// the filesystem root on the platforms Burin ships, and writing it inline
/// would read as a stray path rather than as the deliberate widest grant.
fn filesystem_root_for_read_authority() -> String {
    std::path::Component::RootDir
        .as_os_str()
        .to_string_lossy()
        .into_owned()
}

/// Exact read grants for the user-level rules files the pipeline may load:
/// Burin's own `~/.burin/AGENTS.md`, plus other agents' personal files only
/// when `agent.userRules.includeOtherAgents` opts in. A file the pipeline will
/// not read gets no grant.
fn user_guidance_read_roots(home: &std::path::Path, include_other_agents: bool) -> Vec<String> {
    const OTHER_AGENT_FILES: [&str; 4] = [
        ".codex/AGENTS.override.md",
        ".codex/AGENTS.md",
        ".agents/AGENTS.md",
        ".claude/CLAUDE.md",
    ];
    let mut roots = Vec::new();
    let other_agents: &[&str] = if include_other_agents {
        &OTHER_AGENT_FILES
    } else {
        &[]
    };
    for relative in std::iter::once(&".burin/AGENTS.md").chain(other_agents.iter()) {
        let path = home.join(relative);
        if !path.is_file() {
            continue;
        }
        if let Ok(path) = std::fs::canonicalize(path) {
            let path = path.to_string_lossy().into_owned();
            if !roots.contains(&path) {
                roots.push(path);
            }
        }
    }
    roots
}

/// The roots a confined child can write that Burin can see: the project,
/// the person's configured write roots, and the host's temp roots, canonical
/// where they exist.
///
/// A credential file inside one of these stays off the read denylist.
/// Landlock cannot subtract a file from a writable grant: Harn replaces the
/// grant with the entries beside the denied path, so the child could no longer
/// create anything in the directories along it (burin-labs/harn#9028). Every
/// hermetic test keeps its Burin home inside its project, and that took the
/// project's create authority with it. A child that can write the directory
/// could rename the file out from under a read denial anyway, so the denial
/// buys nothing there.
fn writable_roots(project_root: &std::path::Path, write_roots: &[String]) -> Vec<PathBuf> {
    let mut roots = Vec::new();
    let candidates = [
        project_root.to_path_buf(),
        std::env::temp_dir(),
        PathBuf::from("/tmp"),
        PathBuf::from("/var/tmp"),
    ]
    .into_iter()
    .chain(write_roots.iter().map(PathBuf::from));
    for root in candidates {
        let root = canonical_best_effort(&root);
        if !roots.contains(&root) {
            roots.push(root);
        }
    }
    roots
}

/// The credential files to deny: every one not inside a writable root.
///
/// Containment is by path component, so a sibling of a writable root that
/// merely shares its spelling as a prefix is still denied.
fn credential_read_denials(credentials: Vec<PathBuf>, writable: &[PathBuf]) -> Vec<String> {
    credentials
        .into_iter()
        .filter(|path| {
            let canonical = canonical_best_effort(path);
            !writable.iter().any(|root| canonical.starts_with(root))
        })
        .map(|path| path.to_string_lossy().into_owned())
        .collect()
}

/// The canonical path, or the canonical parent joined with the file name when
/// the file does not exist yet, so `/var` and `/private/var` compare equal.
fn canonical_best_effort(path: &std::path::Path) -> PathBuf {
    if let Ok(canonical) = std::fs::canonicalize(path) {
        return canonical;
    }
    match (path.parent(), path.file_name()) {
        (Some(parent), Some(name)) => canonical_best_effort(parent).join(name),
        _ => path.to_path_buf(),
    }
}

// The update is empty on this pin. It lets a Harn that adds a field compile here
// before the repin, because Harn's consumer check builds this crate against it.
#[allow(clippy::needless_update)]
pub(crate) fn acp_sandbox_config(
    sandbox: SandboxConfig,
    invocation_read_only_roots: &[PathBuf],
    project_root: &std::path::Path,
) -> AcpSandboxConfig {
    // Register the bundled pipelines root as a read-only sandbox root. The
    // standalone binary ships its pipeline tree outside the user's workspace,
    // so harn must be able to read its own `@partials/...` without granting
    // writes or widening process-only roots.
    let mut read_only_roots: Vec<String> = burin_tui_util::paths::resolve_pipelines_root()
        .map(|root| vec![root.to_string_lossy().into_owned()])
        .unwrap_or_default();
    let requested_profile = sandbox.profile.effective_harn_profile();
    // A profile that confines no child process gets no process overlay.
    //
    // The overlay exists to WIDEN a confined child's reach: the presets and
    // toolchain roots below are what let a compiler read its own SDK from
    // outside the workspace while the OS mechanism holds. Under a profile that
    // installs no OS mechanism there is nothing to widen, and handing the
    // overlay over anyway is not inert — it is what arms the mechanism. Harn
    // reads the requested profile and the process policy as two axes, so a
    // populated process policy confines the child even when the profile says
    // the run is unconfined. That is how `--sandbox-profile unrestricted`
    // could print `confinement=disabled` in the receipt and still refuse the
    // agent a path outside the workspace (bc#8365), and it refused `review`
    // the same way, which is what showed the profile was not the variable.
    //
    // `confines_processes()` rather than `confines()`: a Harn profile such as
    // `workspace_paths` keeps path scoping on the in-process file builtins and
    // installs no OS mechanism on a child. No product choice maps there now
    // (`review` moved to `os_hardened` in bc#9380), but the question this
    // branch asks is the child's, so it asks the child's axis.
    //
    // Saying nothing is not the same as saying none. `presets: None` is Harn's
    // spelling of "use the runtime defaults", and those defaults confine:
    // `effective_presets()` resolves it to SystemRuntime, DeveloperToolchains,
    // PackageManagerConfig and UserTemp. Only `Some([])` reaches the prepared
    // run as the `none` preset. `ProcessSandboxPolicy::default()` is `None`, so
    // the branch below asked for the confining default while its comment said
    // it was asking for nothing -- the unconfined intent never travelled as
    // data. It read as correct against the pinned Harn only because that Harn
    // does not enforce process confinement on Linux at all; the v0.10.134
    // candidate does, and refused an outside read under `unrestricted`.
    let confines_children = requested_profile.confines_processes();
    // A profile that scopes NO workspace paths grants Harn's file builtins the
    // operator's own reach, because that is what the flag says it does:
    // "removes OS confinement AND workspace path scoping, so the agent runs
    // with the operator's own authority".
    //
    // Without this the file surface stayed scoped to the workspace plus the
    // narrow rows below, and `look` answered every outside path with
    // "<path> does not exist" for files plainly on disk, because the existence
    // probe collapses a scope denial to false (bc#8443). Granting the root is
    // what makes the honest answer available; naming the refusal is the other
    // half, and a refusal that no longer happens needs no name.
    //
    // READ ONLY. The VM enforces read-but-never-write on a read-only root, so
    // this widens what the agent can see and nothing about what it can change.
    if external_path_authority(sandbox.profile) {
        let everything = filesystem_root_for_read_authority();
        if !read_only_roots.contains(&everything) {
            read_only_roots.push(everything);
        }
    }
    let requested_profile = Some(requested_profile);
    // A confined child writes its workspace, its session temp dir and the
    // toolchain caches, which is the verifier authority every confining row in
    // `spec/sandbox-profile-mapping.toml` promises. Harn used to derive that
    // from the session's in-process workspace write, so under `review`, whose
    // tools edit nothing, a child could write nothing and every recorded test
    // command the reviewer re-ran was refused on its first write (bc#9830).
    // Read-only roots and everything outside stay refused to the child.
    let mut process = if confines_children {
        harn_vm::orchestration::ProcessSandboxPolicy {
            allow_child_workspace_write: true,
            ..sandbox.process
        }
    } else {
        harn_vm::orchestration::ProcessSandboxPolicy {
            presets: Some(Vec::new()),
            ..Default::default()
        }
    };

    if let Some(home) = burin_tui_util::paths::home_dir() {
        read_only_roots.extend(user_guidance_read_roots(
            &home,
            burin_tui_util::agent_config::load().user_rules_include_other_agents(),
        ));
    }

    // Invocation-scoped product inputs (currently an LLM replay fixture) are
    // exact files, not directory capabilities. They belong only on Harn's
    // filesystem-read surface: the pipeline loader reads them directly and no
    // child process or write operation needs authority over them.
    for root in invocation_read_only_roots {
        let root = root.to_string_lossy().into_owned();
        if !read_only_roots.contains(&root) {
            read_only_roots.push(root);
        }
    }

    // The static toolchain read-root registry. Surface each row READ-ONLY so
    // the agent can `read`/`run` against real SDK headers, crate sources, and
    // installed packages. Append to BOTH:
    //   * `read_only_roots`  → widens Harn fs builtins (harness.fs.read_text)
    //   * `process.read_roots` → lets child `run` processes open the same files
    // The harn VM enforces read-but-not-write for read-only roots (see harn-vm
    // `read_only_roots_are_granted_read_but_never_write`), so this never grants
    // write access outside the workspace.
    //
    // The registry is fixed independently of the current tool call. Workspace
    // paths already have their own authority and need no additional read root.
    let canonical_workspace = std::fs::canonicalize(project_root).ok();
    for root in toolchain_read_roots() {
        // The workspace already grants this tree. Adding an automatic read-only
        // grant would revoke workspace writes, including package-cache locks.
        if canonical_workspace
            .as_deref()
            .is_some_and(|workspace| std::path::Path::new(&root).starts_with(workspace))
        {
            continue;
        }
        if !read_only_roots.contains(&root) {
            read_only_roots.push(root.clone());
        }
        // Harn's file-read surface always gets the row. The child-process
        // surface gets it only when a child is confined; on an unconfined
        // profile a non-empty `read_roots` is itself the thing that arms the
        // OS mechanism, so adding rows there would re-confine the run this
        // function just decided not to confine.
        if confines_children && !process.read_roots.contains(&root) {
            process.read_roots.push(root);
        }
    }

    // The person's declared external read roots (bc#9380), projected with the
    // same two-surface rule as the registry rows above and for the same
    // reason: Harn's file builtins always get the root READ ONLY, and a
    // confined child gets it as a read root, while an unconfined child gets
    // nothing because a non-empty `read_roots` would re-arm the mechanism. The
    // workspace boundary already admits these through the approval policy's
    // `external_roots`, which is the same list.
    // The enclosing repository's git metadata (bc#12352), and the working tree
    // of a repository that starts above the workspace, travel the same way.
    let git_roots = git_metadata::read_roots(project_root);
    for root in sandbox.external_read_roots.iter().chain(&git_roots) {
        if !read_only_roots.contains(root) {
            read_only_roots.push(root.clone());
        }
        if confines_children && !process.read_roots.contains(root) {
            process.read_roots.push(root.clone());
        }
    }

    // Burin's own credential files, subtracted from every grant above and from
    // any root the person declares (bc#9826). Harn checks the denylist before
    // any grant, on both the child's OS mechanism and its own file builtins, so
    // a granted Burin home no longer carries the saved-key store with it. Only
    // on a confining profile: on an unconfined one a populated process policy
    // is what arms the mechanism, and the operator's own authority reads them.
    if confines_children && process.allow_tcp_loopback {
        // A loopback run can already reach every local listener, so sockets in
        // the shared workspace temp dir (where the JVM's attach socket binds for
        // Mockito) add no reach. Harn leaves that grant to the host.
        let policy = harn_vm::orchestration::CapabilityPolicy {
            workspace_roots: vec![project_root.to_string_lossy().into_owned()],
            ..Default::default()
        };
        if let Some(temp) = harn_vm::process_sandbox::workspace_local_tmpdir(&policy) {
            let temp = temp.to_string_lossy().into_owned();
            if !process.unix_socket_roots.contains(&temp) {
                process.unix_socket_roots.push(temp);
            }
        }
    }

    if confines_children {
        let writable = writable_roots(project_root, &process.write_roots);
        for path in credential_read_denials(burin_tui_host::credential_file_paths(), &writable) {
            if !process.read_deny_roots.contains(&path) {
                process.read_deny_roots.push(path);
            }
        }
    }

    AcpSandboxConfig {
        read_only_roots,
        process,
        child_network_allow: crate::child_network::allowlist(
            confines_children,
            &sandbox.network_allow,
        ),
        // Harn owns enforcement; Burin carries the resolved operator choice.
        // Always state the default explicitly so process-root inference cannot
        // become a second owner of the product's confinement decision.
        requested_profile,
        ..Default::default()
    }
}

#[cfg(test)]
#[path = "sandbox_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "sandbox_workspace_toolchain_tests.rs"]
mod workspace_toolchain_tests;

#[cfg(test)]
#[path = "sandbox_preflight_setup_tests.rs"]
mod preflight_setup_tests;
