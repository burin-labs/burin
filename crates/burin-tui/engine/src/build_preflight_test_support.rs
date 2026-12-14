//! Fixtures shared by the two halves of the build-preflight authority tests:
//! the compiler wrapper cases and the build output directory cases.
//!
//! They live here rather than in either file because both need the same
//! confinement fixture, and a second copy of a confinement fixture is a second
//! definition of what "the run's ceiling" means.

#![cfg(test)]

/// Every variable cargo consults when resolving a compiler wrapper, plus the
/// one that selects the user configuration. Declared in one place so a case
/// cannot clear a subset and be decided by the leftover: this repository's own
/// build sets `RUSTC_WRAPPER`, and a test that forgot it measured that value
/// instead of its own fixture.
pub(crate) const WRAPPER_ENVIRONMENT: &[&str] = &[
    "RUSTC_WRAPPER",
    "RUSTC_WORKSPACE_WRAPPER",
    "CARGO_BUILD_RUSTC_WRAPPER",
    "CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER",
    "CARGO_HOME",
];

/// Write `<root>/.cargo/config.toml`.
pub(crate) fn write_cargo_config(root: &std::path::Path, body: &str) {
    let cargo = root.join(".cargo");
    std::fs::create_dir_all(&cargo).expect("cargo dir");
    std::fs::write(cargo.join("config.toml"), body).expect("project cargo config");
}

/// The names the launcher holds and the child will not, from the owner of
/// that rule.
///
/// Not a list written here. `declared_session_environment` is the same
/// function `prepared_headless_coding_run` calls, so if the product ever
/// admits a wrapper variable, these cases follow it instead of asserting
/// against it.
pub(crate) fn withheld_like_the_child() -> Vec<String> {
    crate::run_authority::declared_session_environment(
        &crate::run_authority::host_runtime_environment_names(),
        &[],
    )
    .expect("the session environment owner must answer")
    .dropped
}

/// The confinement a real run resolves, for a project root of the case's
/// choosing.
///
/// Built through `acp_sandbox_config`, the same seam
/// `prepared_headless_coding_run` uses, so the roots and the profile are
/// the run's and not a second opinion about them. Only the workspace root
/// is the fixture's.
pub(crate) fn confined_probe_policy(
    project: &std::path::Path,
) -> harn_vm::orchestration::CapabilityPolicy {
    let resolved = crate::sandbox::acp_sandbox_config(
        crate::sandbox::SandboxConfig {
            profile: crate::sandbox::SandboxProfileChoice::Worktree,
            profile_source: crate::sandbox::SandboxProfileSource::default(),
            ..Default::default()
        },
        &[],
        project,
    );
    #[allow(clippy::needless_update)]
    harn_vm::orchestration::CapabilityPolicy {
        workspace_roots: vec![project.to_string_lossy().into_owned()],
        read_only_roots: resolved.read_only_roots,
        sandbox_profile: resolved
            .requested_profile
            .expect("Burin always states its resolved sandbox profile"),
        #[allow(clippy::useless_conversion)]
        process_sandbox: resolved.process.into(),
        ..harn_vm::orchestration::CapabilityPolicy::default()
    }
}

/// Whether this host can install the confinement `policy` asks for,
/// answered by the seam the probe itself goes through.
///
/// Deliberately not `active_backend_available()`. On Linux that is the OR
/// of seccomp and Landlock, so it answers "available" on a host with
/// seccomp and no Landlock, while `os_hardened` requires Landlock and
/// refuses. Measured on a Blacksmith Linux runner, where the seam returns
/// `SandboxMechanismUnavailable { mechanism: LinuxLandlock, availability:
/// AbsentOnHost, profile: OsHardened, requirement: Profile }`. A case that
/// branches on a parallel question rather than this one branches the
/// wrong way exactly where it matters.
pub(crate) fn confinement_installs_under(
    policy: &harn_vm::orchestration::CapabilityPolicy,
) -> Result<(), String> {
    harn_vm::orchestration::push_execution_policy(policy.clone());
    let admitted = harn_vm::process_sandbox::std_command_for("cargo", &["--version".to_string()]);
    harn_vm::orchestration::pop_execution_policy();
    admitted.map(|_| ()).map_err(|error| format!("{error:?}"))
}
