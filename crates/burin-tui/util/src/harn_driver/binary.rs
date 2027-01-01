//! Finding a `harn` binary, and checking it is the one the project pins.
//!
//! [`find_harn_binary`] deliberately falls back to whatever `harn` is on
//! `PATH`, which is right for "run something" and wrong for "run the pinned
//! runtime": an old binary reports its own missing stdlib exports as though
//! the project's code were broken. [`resolve_harn_binary`] pairs the search
//! with the `.harn-version` pin so a caller that needs the pin verified asks
//! for it here instead of re-deriving the comparison (bc#5347).

use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use anyhow::{anyhow, Result};

/// Names the executable that answers as Harn. A process whose own executable
/// is this path runs Harn instead of Burin. Children inherit it, so Harn's
/// re-executions of `current_exe` stay Harn without a file named `harn`.
pub const LINKED_HARN_ENV: &str = "BURIN_LINKED_HARN";

static LINKED_HARN: OnceLock<PathBuf> = OnceLock::new();

/// Record that this executable carries the Harn CLI, so Burin's own Harn
/// spawns run it rather than looking for a separate `harn`. Only a binary
/// that dispatches [`LINKED_HARN_ENV`] to Harn may call this.
pub fn register_linked_harn() {
    if let Ok(exe) = std::env::current_exe() {
        let _ = LINKED_HARN.set(exe);
    }
}

/// Whether [`LINKED_HARN_ENV`] names this process's own executable.
pub fn linked_harn_requested() -> bool {
    let Some(named) = std::env::var_os(LINKED_HARN_ENV) else {
        return false;
    };
    let canonical = |path: &Path| std::fs::canonicalize(path).ok();
    match std::env::current_exe() {
        Ok(exe) => canonical(Path::new(&named)).is_some_and(|named| Some(named) == canonical(&exe)),
        Err(_) => false,
    }
}

/// Mark this process as Harn for every child it starts, before it runs Harn.
pub fn propagate_linked_harn() {
    if let Ok(exe) = std::env::current_exe() {
        std::env::set_var(LINKED_HARN_ENV, exe);
    }
}

/// A `harn` binary together with whether the project supplied it.
///
/// A binary found inside the project (its own `scripts/harnw`, or a
/// `Sources/BurinCore/Resources/bin/harn` that is not this build's checkout)
/// is the project's code. [`HarnBinary::command`] starts it the way every
/// project child starts, through [`crate::repo_command`], so it never inherits
/// a provider credential, and [`HarnBinary::receives_provider_credentials`]
/// tells credential handoff to give it none (bc#9934). A binary the person
/// named, bundled with Burin, or installed on the machine is trusted to call
/// models with them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HarnBinary {
    path: PathBuf,
    project_supplied: bool,
    linked: bool,
}

impl HarnBinary {
    fn trusted(path: PathBuf) -> Self {
        Self {
            path,
            project_supplied: false,
            linked: false,
        }
    }

    fn project_supplied(path: PathBuf) -> Self {
        Self {
            path,
            project_supplied: true,
            linked: false,
        }
    }

    fn linked(path: PathBuf) -> Self {
        Self {
            path,
            project_supplied: false,
            linked: true,
        }
    }

    /// The environment entry a launch of [`Self::path`] needs to run Harn:
    /// present when the path is Burin's own executable. A caller that writes
    /// a launch spec for another program to start must carry it.
    pub fn launch_env(&self) -> Option<(&'static str, &Path)> {
        self.linked
            .then_some((LINKED_HARN_ENV, self.path.as_path()))
    }

    /// A path that runs this Harn without [`Self::launch_env`], for a child
    /// that may replace its environment: a `harn` link or `harn.cmd` shipped
    /// beside this executable, else [`Self::path`].
    pub fn path_without_env(&self) -> PathBuf {
        if self.linked {
            for name in ["harn", "harn.cmd"] {
                let sibling = self.path.with_file_name(name);
                if sibling.is_file() {
                    return sibling;
                }
            }
        }
        self.path.clone()
    }

    /// Prepare an executable for a child that cannot carry `launch_env`.
    /// The caller owns `directory` and keeps it alive for the child. Give the
    /// linked executable the name Harn dispatches on; a neighboring `harn`
    /// may be a different version and cannot stand in for the linked runtime.
    pub fn path_without_env_in(&self, directory: &Path) -> Result<PathBuf> {
        if !self.linked {
            return Ok(self.path.clone());
        }
        std::fs::create_dir_all(directory)?;
        let name = if cfg!(windows) { "harn.exe" } else { "harn" };
        let entry = directory.join(name);
        #[cfg(unix)]
        std::os::unix::fs::symlink(&self.path, &entry)?;
        #[cfg(windows)]
        if std::fs::hard_link(&self.path, &entry).is_err() {
            std::fs::copy(&self.path, &entry)?;
        }
        Ok(entry)
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Whether this binary may be handed provider credentials.
    pub fn receives_provider_credentials(&self) -> bool {
        !self.project_supplied
    }

    /// A command that runs this binary. The only way Burin starts a `harn`
    /// it discovered.
    pub fn command(&self) -> std::process::Command {
        let mut command =
            crate::repo_command::harn_command(&self.path, self.receives_provider_credentials());
        command.envs(self.launch_env());
        command
    }
}

impl std::ops::Deref for HarnBinary {
    type Target = Path;

    fn deref(&self) -> &Path {
        &self.path
    }
}

/// Resolve the `harn` binary, mirroring `findHarnBinary` in `paths.ts`:
/// 1. `BURIN_HARN_BINARY` / `HARN_BINARY` env,
/// 2. this executable, when it carries Harn ([`register_linked_harn`]),
/// 3. bundled `<root>/Sources/BurinCore/Resources/bin/harn` (walk up),
/// 4. repo wrapper `<root>/scripts/harnw` (walk up),
/// 5. `harn` on `PATH`,
/// 6. `~/.cargo/bin/harn`.
pub fn find_harn_binary(project_root: &str) -> Option<HarnBinary> {
    find_harn_binary_with_environment(project_root, &|name| std::env::var_os(name))
}

fn find_harn_binary_with_environment(
    project_root: &str,
    lookup: &dyn Fn(&str) -> Option<std::ffi::OsString>,
) -> Option<HarnBinary> {
    // A folder that is not trusted must never supply the binary this process
    // runs, so its root drops out of both walks below. `None` rather than an empty
    // root: an empty start walks relative paths, which resolve against the
    // working directory, which is that same workspace.
    let project_walk = |parts: &[&str]| {
        (crate::workspace_authority::project_config_readable()
            && crate::workspace_trust::allows_project_programs(project_root.as_ref()))
        .then(|| walk_up(project_root, parts))
        .flatten()
    };
    if let Some(path) = harn_binary_from_lookup(lookup) {
        return Some(HarnBinary::trusted(path));
    }
    if let Some(exe) = LINKED_HARN.get() {
        return Some(HarnBinary::linked(exe.clone()));
    }
    let bundled_name = if cfg!(windows) { "harn.exe" } else { "harn" };
    for candidate in crate::paths::bundled_resource_candidates(bundled_name, bundled_name) {
        if candidate.is_file() {
            return Some(HarnBinary::trusted(candidate));
        }
    }
    // The checkout this build was compiled from is Burin's own, so a project
    // walk that lands on that same binary is not the project's code.
    let build_checkout = option_env!("CARGO_MANIFEST_DIR").and_then(|manifest_dir| {
        walk_up(
            manifest_dir,
            &["Sources", "BurinCore", "Resources", "bin", "harn"],
        )
    });
    if let Some(p) = project_walk(&["Sources", "BurinCore", "Resources", "bin", "harn"]) {
        return Some(if build_checkout.as_deref() == Some(p.as_path()) {
            HarnBinary::trusted(p)
        } else {
            HarnBinary::project_supplied(p)
        });
    }
    if let Some(p) = build_checkout {
        return Some(HarnBinary::trusted(p));
    }
    if let Some(p) = project_walk(&["scripts", "harnw"]) {
        return Some(HarnBinary::project_supplied(p));
    }
    if let Ok(path) = which_with_path("harn", lookup("PATH")) {
        return Some(HarnBinary::trusted(path));
    }
    if let Some(home) = crate::paths::home_dir_from_environment(lookup) {
        let cargo = home.join(".cargo").join("bin").join("harn");
        if cargo.exists() {
            return Some(HarnBinary::trusted(cargo));
        }
    }
    None
}

/// Normalize a harn version for comparison: `.harn-version` writes `v0.10.39`
/// and `harn --version` reports `harn 0.10.39`, which are the same version.
fn normalize_harn_version(raw: &str) -> String {
    raw.trim()
        .strip_prefix("harn")
        .unwrap_or(raw.trim())
        .trim()
        .trim_start_matches('v')
        .trim()
        .to_string()
}

/// Ask a harn binary what version it is. `None` when it cannot be run or says
/// nothing usable — an answer we do not have, never an assumed match.
fn reported_harn_version(binary: &Path) -> Option<String> {
    let output = crate::repo_command::repo_command(binary)
        .arg("--version")
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let first = text.lines().next()?;
    let normalized = normalize_harn_version(first);
    (!normalized.is_empty()).then_some(normalized)
}

/// The version `binary` runs: the linked one for this executable, else asked.
fn binary_harn_version(binary: &HarnBinary) -> Option<String> {
    if binary.linked {
        let linked = normalize_harn_version(crate::product_info::linked_harn().version);
        return (!linked.is_empty()).then_some(linked);
    }
    reported_harn_version(binary.path())
}

/// A resolved `harn` binary together with whether it is the version the project
/// pins in `.harn-version`.
///
/// [`find_harn_binary`] deliberately falls back to whatever `harn` is on `PATH`,
/// which is right for "run something" but wrong for "run the pinned runtime": a
/// developer with an old `harn` on `PATH` gets that binary's behavior — missing
/// stdlib exports, absent builtins — reported as if the project's own code were
/// broken. Callers that need the pin verified ask for it here rather than each
/// re-deriving the comparison (bc#5347).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ResolvedHarnBinary {
    /// The binary [`find_harn_binary`] selected.
    pub path: PathBuf,
    /// The version `.harn-version` pins, normalized. `None` when the project
    /// pins no version.
    pub pinned_version: Option<String>,
    /// The version the binary reports, normalized. `None` when it could not be
    /// asked.
    pub reported_version: Option<String>,
}

impl ResolvedHarnBinary {
    /// `true` only when this binary is POSITIVELY known to be the pinned one:
    /// it reported a version and that version is the pin. A binary that would
    /// not say what it is fails this check, because "we could not tell" is not
    /// confirmation — that is how a broken or half-installed runtime gets used
    /// as though it were the pinned one, and its own defects then read as the
    /// project's. A project that pins nothing has nothing to confirm.
    #[must_use]
    pub fn is_confirmed_pinned(&self) -> bool {
        match (
            self.pinned_version.as_deref(),
            self.reported_version.as_deref(),
        ) {
            (None, _) => true,
            (Some(pinned), Some(reported)) => pinned == reported,
            (Some(_), None) => false,
        }
    }

    /// One sentence explaining why this binary is not confirmed as the pinned
    /// one, or `None` when [`Self::is_confirmed_pinned`] holds. Distinguishes a
    /// version that disagrees from one that could not be read, because the two
    /// need different fixes.
    #[must_use]
    pub fn pin_mismatch(&self) -> Option<String> {
        if self.is_confirmed_pinned() {
            return None;
        }
        let pinned = self.pinned_version.as_deref().unwrap_or("unknown");
        let path = self.path.display();
        Some(match self.reported_version.as_deref() {
            Some(reported) => format!(
                "{path} is harn {reported}, but this project pins {pinned} — run \
                 ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY"
            ),
            None => format!(
                "{path} would not report a version, so it cannot be confirmed as the pinned harn \
                 {pinned} — run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY"
            ),
        })
    }
}

/// Resolve the `harn` binary and check it against the project's pin.
///
/// Costs one `harn --version` subprocess, so reach for it where running the
/// wrong version would produce a confusing failure rather than an obvious one.
#[must_use]
pub fn resolve_harn_binary(project_root: &str) -> Option<ResolvedHarnBinary> {
    let binary = find_harn_binary(project_root)?;
    let reported_version = binary_harn_version(&binary);
    Some(ResolvedHarnBinary {
        pinned_version: crate::session_commands::pinned_harn_version(project_root)
            .map(|pinned| normalize_harn_version(&pinned)),
        reported_version,
        path: binary.path,
    })
}

/// Resolve the `harn` that runs Burin's own bundled pipelines, refusing one
/// that is not the Harn this build links.
///
/// Those pipelines are written against the linked runtime. [`find_harn_binary`]
/// can land on any `harn` on `PATH`, and an older one fails to compile them, which
/// callers that degrade silently then report as their own failure. A dev binary
/// copied out of its tree picked `harn 0.10.134` from `PATH` and every session
/// title reported "unrecognized failure" for a `pick` compile error. Refusing
/// here names both versions and where the binary came from instead.
///
/// An explicit `BURIN_HARN_BINARY` / `HARN_BINARY` is the operator's choice
/// and is trusted as is; only a binary found by discovery is checked.
pub fn find_pipeline_harn_binary(project_root: &str) -> Result<HarnBinary> {
    find_pipeline_harn_binary_with_environment(project_root, &|name| std::env::var_os(name))
}

/// Resolve over captured launcher inputs without consulting later process env.
pub fn find_pipeline_harn_binary_with_environment(
    project_root: &str,
    lookup: &dyn Fn(&str) -> Option<std::ffi::OsString>,
) -> Result<HarnBinary> {
    if let Some(path) = harn_binary_from_lookup(lookup) {
        return Ok(HarnBinary::trusted(path));
    }
    let binary = find_harn_binary_with_environment(project_root, lookup).ok_or_else(|| {
        anyhow!("Harn binary not found. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY.")
    })?;
    let linked = normalize_harn_version(crate::product_info::linked_harn().version);
    if linked.is_empty() {
        return Ok(binary);
    }
    let reported = if binary.linked {
        Some(linked.clone())
    } else {
        cached_reported_harn_version(binary.path())
    };
    match pipeline_harn_mismatch(binary.path(), reported.as_deref(), &linked) {
        Some(mismatch) => Err(anyhow::Error::new(mismatch)),
        None => Ok(binary),
    }
}

/// A resolved `harn` refused for Burin's bundled pipelines. Its text names the
/// binary's path, the version it reported and the version this build links,
/// and carries no process output, so callers may log it as is.
#[derive(Debug)]
pub struct PipelineHarnMismatch(String);

impl std::fmt::Display for PipelineHarnMismatch {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for PipelineHarnMismatch {}

/// Why `path` may not run the bundled pipelines, or `None` when it reported
/// exactly the linked version. A binary that would not say its version is
/// refused too: an answer we do not have is not a match.
fn pipeline_harn_mismatch(
    path: &Path,
    reported: Option<&str>,
    linked: &str,
) -> Option<PipelineHarnMismatch> {
    let path = path.display();
    match reported {
        Some(reported) if reported == linked => None,
        Some(reported) => Some(PipelineHarnMismatch(format!(
            "{path} is harn {reported}, but this build links harn {linked}; its bundled \
             pipelines need that version. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY."
        ))),
        None => Some(PipelineHarnMismatch(format!(
            "{path} would not report its version, so it cannot be confirmed as the harn \
             {linked} this build links. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY."
        ))),
    }
}

/// The existing binary named by `BURIN_HARN_BINARY`, else by `HARN_BINARY`.
fn harn_binary_from_lookup(lookup: &dyn Fn(&str) -> Option<std::ffi::OsString>) -> Option<PathBuf> {
    ["BURIN_HARN_BINARY", "HARN_BINARY"]
        .into_iter()
        .filter_map(|name| lookup(name).and_then(|value| value.into_string().ok()))
        .map(PathBuf::from)
        .find(|path| path.exists())
}

/// [`reported_harn_version`] once per binary path for the life of the process,
/// so the check costs one subprocess, not one per pipeline run.
fn cached_reported_harn_version(path: &Path) -> Option<String> {
    use std::collections::HashMap;
    use std::sync::{Mutex, OnceLock};
    static SEEN: OnceLock<Mutex<HashMap<PathBuf, Option<String>>>> = OnceLock::new();
    let seen = SEEN.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some(known) = seen.lock().ok().and_then(|map| map.get(path).cloned()) {
        return known;
    }
    let reported = reported_harn_version(path);
    if let Ok(mut map) = seen.lock() {
        map.insert(path.to_path_buf(), reported.clone());
    }
    reported
}

pub(super) fn walk_up(start: &str, parts: &[&str]) -> Option<PathBuf> {
    let mut current = PathBuf::from(start);
    for _ in 0..10 {
        let mut candidate = current.clone();
        for part in parts {
            candidate.push(part);
        }
        if candidate.exists() {
            return Some(candidate);
        }
        match current.parent() {
            Some(parent) if parent != current => current = parent.to_path_buf(),
            _ => break,
        }
    }
    None
}

/// Minimal `which`: scan `PATH` for an executable named `name`.
fn which_with_path(name: &str, path: Option<std::ffi::OsString>) -> Result<PathBuf> {
    let path_var = path.ok_or_else(|| anyhow!("PATH unset"))?;
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(name);
        if candidate.is_file() {
            return Ok(candidate);
        }
    }
    Err(anyhow!("{name} not found on PATH"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn environment_free_entry_preserves_linked_and_supplied_executables() {
        let directory = tempfile::tempdir().unwrap();
        let executable = directory.path().join("burin");
        std::fs::write(&executable, b"linked runtime fixture").unwrap();
        let sibling = if cfg!(windows) { "harn.exe" } else { "harn" };
        std::fs::write(directory.path().join(sibling), b"different runtime").unwrap();
        let linked = HarnBinary::linked(executable.clone());
        let entry = linked
            .path_without_env_in(&directory.path().join("owned-runner"))
            .unwrap();
        assert_eq!(entry.file_stem().unwrap(), "harn");
        assert_eq!(std::fs::read(&entry).unwrap(), b"linked runtime fixture");

        let supplied = HarnBinary::trusted(executable.clone());
        let unused = directory.path().join("unused-runner");
        assert_eq!(supplied.path_without_env_in(&unused).unwrap(), executable);
        assert!(!unused.exists());
    }

    #[test]
    fn captured_executable_selection_does_not_follow_a_later_process_override() {
        let guard = crate::test_env::EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY"]);
        let directory = tempfile::tempdir().unwrap();
        let first = directory.path().join("captured-harn");
        let later = directory.path().join("later-harn");
        std::fs::write(&first, "synthetic captured executable").unwrap();
        std::fs::write(&later, "synthetic later executable").unwrap();
        guard.set("BURIN_HARN_BINARY", &later);
        let captured =
            |name: &str| (name == "BURIN_HARN_BINARY").then(|| first.clone().into_os_string());
        assert_eq!(
            find_pipeline_harn_binary("/unused-project").unwrap().path(),
            later
        );
        let selected =
            find_pipeline_harn_binary_with_environment("/unused-project", &captured).unwrap();
        assert_eq!(selected.path(), first);
        assert!(selected.receives_provider_credentials());
    }

    #[test]
    fn harn_version_strings_normalize_across_their_two_spellings() {
        // `.harn-version` writes the tag, `harn --version` writes the binary
        // banner; the same version must compare equal through both.
        assert_eq!(normalize_harn_version("v0.10.39\n"), "0.10.39");
        assert_eq!(normalize_harn_version("harn 0.10.39"), "0.10.39");
        assert_eq!(normalize_harn_version("  0.10.39  "), "0.10.39");
    }

    /// A `harn` the project ships is the project's code: it is never handed a
    /// provider credential, while a binary the person names keeps them
    /// (bc#9934).
    #[cfg(unix)]
    #[test]
    fn a_project_supplied_harn_never_inherits_provider_credentials() {
        let guard =
            crate::test_env::EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "OPENAI_API_KEY"]);
        guard.set("OPENAI_API_KEY", "sk-dummy-canary");
        let project = tempfile::tempdir().expect("project");
        let harn = project.path().join("Sources/BurinCore/Resources/bin/harn");
        crate::test_exec::publish_shell_stub(&harn, r#"echo "${OPENAI_API_KEY:-ABSENT}""#);
        let report = |binary: &HarnBinary| {
            let output = binary.command().output().expect("run the stub");
            String::from_utf8(output.stdout).unwrap().trim().to_string()
        };

        let before = find_harn_binary(project.path().to_str().unwrap());
        assert!(before.is_none_or(|found| found.path() != harn.as_path()));
        crate::workspace_trust::declare_trusted_for_run(&project.path().to_string_lossy());
        let found = find_harn_binary(project.path().to_str().unwrap()).expect("found");
        assert_eq!(found.path(), harn.as_path());
        assert!(!found.receives_provider_credentials());
        assert_eq!(report(&found), "ABSENT");

        // Control: the same file named by the person is trusted with the key.
        guard.set("BURIN_HARN_BINARY", &harn);
        let named = find_harn_binary(project.path().to_str().unwrap()).expect("found");
        assert!(named.receives_provider_credentials());
        assert_eq!(report(&named), "sk-dummy-canary");
    }

    /// The stale-PATH case: a PATH `harn 0.10.134` against a build linking 0.10.140
    /// must be refused with both versions and the binary's location.
    #[test]
    fn a_pipeline_harn_must_report_the_linked_version() {
        let path = PathBuf::from("/Users/someone/.cargo/bin/harn");
        let stale = pipeline_harn_mismatch(&path, Some("0.10.134"), "0.10.140")
            .expect("an older harn is refused")
            .to_string();
        for needle in ["0.10.134", "0.10.140", "/Users/someone/.cargo/bin/harn"] {
            assert!(stale.contains(needle), "{stale}");
        }
        assert!(pipeline_harn_mismatch(&path, None, "0.10.140").is_some());
        assert!(pipeline_harn_mismatch(&path, Some("0.10.140"), "0.10.140").is_none());
    }

    #[test]
    fn pin_is_confirmed_only_by_a_version_that_matches() {
        let resolved = |pinned: Option<&str>, reported: Option<&str>| ResolvedHarnBinary {
            path: PathBuf::from("/usr/local/bin/harn"),
            pinned_version: pinned.map(str::to_string),
            reported_version: reported.map(str::to_string),
        };

        // The bc#5347 case: a stale binary on PATH against a newer pin.
        let stale = resolved(Some("0.10.39"), Some("0.10.20"));
        assert!(!stale.is_confirmed_pinned());
        let message = stale
            .pin_mismatch()
            .expect("a differing version is a mismatch");
        assert!(message.contains("0.10.20"), "{message}");
        assert!(message.contains("0.10.39"), "{message}");
        assert!(message.contains("fetch-harn.sh"), "{message}");

        let matching = resolved(Some("0.10.39"), Some("0.10.39"));
        assert!(matching.is_confirmed_pinned());
        assert_eq!(matching.pin_mismatch(), None);

        // A binary that will not say what it is cannot be confirmed. Treating
        // silence as agreement is how a half-installed runtime gets used as the
        // pinned one and its own defects read as the project's.
        let silent = resolved(Some("0.10.39"), None);
        assert!(!silent.is_confirmed_pinned());
        let message = silent
            .pin_mismatch()
            .expect("an unreadable version is a mismatch");
        assert!(message.contains("would not report a version"), "{message}");

        // Nothing pinned means nothing to confirm.
        let unpinned = resolved(None, Some("0.10.20"));
        assert!(unpinned.is_confirmed_pinned());
        assert_eq!(unpinned.pin_mismatch(), None);
    }
}
