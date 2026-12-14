//! Whether a run's build can reach the linker, asked only of the runs that
//! need it.
//!
//! Split out of `compiler_wrapper` because it is a different question asked
//! through a different seam: the compile probe compiles a library through the
//! probe's own process seam, while this builds a binary through the seam the
//! run's tools actually spawn through. Keeping them in one file made the
//! larger one carry two mechanisms (bc#9079).

use std::path::Path;
use std::time::Instant;

use super::build_probe_runtime::{BuildProbeContext, BUILD_PROBE_TIMEOUT};
use super::compiler_wrapper::PushedPolicy;

/// Whether this run can produce an executable, asked only of runs that need
/// one.
///
/// Separate from [`WrapperProbe`] because it answers a different question
/// through a different mechanism. The wrapper probe compiles a LIBRARY, which
/// is what bc#9061 made it, because a binary drags in the platform linker and
/// the linker sits outside the run's roots. That was the right call: its link
/// failures were false refusals, and worse, the linker's command line names
/// the build output directory, so the failure read as an unwritable directory
/// and people were told to move it.
///
/// But it left runs that must produce a binary passing a preflight that never
/// linked anything, then dying at the linker after the model work is already
/// paid for. This probe closes that, and it does so through the seam the run's
/// own tools spawn through rather than the probe's, because a link decision
/// taken through a different seam cannot answer a question about the run.
///
/// It is conditional on purpose. The compile probe applies to Rust projects;
/// linking also requires the run to declare an executable build (bc#9079).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum LinkProbe {
    /// This run did not declare that it needs an executable, so nothing was
    /// linked and nothing is claimed. Recorded rather than omitted: a reader
    /// must be able to tell a run that linked successfully from one that was
    /// never asked to.
    ///
    /// The reason is carried because "nobody asked" has four different causes
    /// and one of them is a real gap. A run whose verifier this host does not
    /// recognise is not the same as one that said it needs nothing, and
    /// folding them together would hide the coverage hole inside a state that
    /// reads like a decision (#9079).
    NotRequired { reason: LinkNotRequiredReason },
    /// A trivial binary linked under the run's own confinement.
    Ready,
    /// The link failed. This is the refusal case, and the remedy is the run's
    /// roots, never the output directory.
    Unavailable { linker: String, outcome: String },
    /// The probe could not answer, with the same contract as the other
    /// `Unmeasured` arms: nothing is declared and the reason is carried.
    Unmeasured { reason: String },
}

/// What this run said about needing to produce an executable.
///
/// The typed field the preflight reads. Set once at the seam that owns the
/// run's shape, and never re-derived by a consumer: two owners of one decision
/// disagree eventually (#9079).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LinkRequirement {
    /// Probe the linker before the run starts.
    Required,
    /// Do not probe, and record why nobody asked.
    NotRequired { reason: LinkNotRequiredReason },
}

impl LinkRequirement {
    /// Rebuild the decision from the three values its owner wrote onto the
    /// pipeline-input overlay.
    ///
    /// The encoding lives here, beside the enum, so the side that writes it
    /// and the side that reads it cannot drift. This is reading a decision
    /// back, not making one: the answer was settled by the goal input.
    ///
    /// An unreadable reason becomes `NoVerifier`, which claims the least. It
    /// would be wrong to read a missing reason as `Required` and pay for a
    /// probe nobody asked for, and worse to read it as `DerivedNonLinking`,
    /// which would assert a derivation that never happened.
    pub fn from_overlay(needs_link: bool, reason: Option<&str>, verifier: Option<&str>) -> Self {
        if needs_link {
            return Self::Required;
        }
        let reason = match reason {
            Some("declared_false") => LinkNotRequiredReason::DeclaredFalse,
            Some("derived_non_linking") => LinkNotRequiredReason::DerivedNonLinking,
            Some("verifier_unrecognised") => LinkNotRequiredReason::VerifierUnrecognised {
                verifier: verifier.unwrap_or_default().to_string(),
            },
            _ => LinkNotRequiredReason::NoVerifier,
        };
        Self::NotRequired { reason }
    }

    /// The three values to write onto the overlay, as the reader expects them.
    pub fn overlay_parts(&self) -> (bool, &'static str, Option<String>) {
        match self {
            Self::Required => (true, "required", None),
            Self::NotRequired { reason } => (
                false,
                reason.as_str(),
                match reason {
                    LinkNotRequiredReason::VerifierUnrecognised { verifier } => {
                        Some(verifier.clone())
                    }
                    _ => None,
                },
            ),
        }
    }
}

/// Why a run was never asked whether it can link.
///
/// Typed rather than prose so a reader can count them. `VerifierUnrecognised`
/// is the one that matters: it is the coverage gap the recognition list
/// leaves, and it has to be visible in the receipt rather than inferred from
/// its absence.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LinkNotRequiredReason {
    /// The run's contract said it needs no executable. A declaration, honoured.
    DeclaredFalse,
    /// No contract declaration, and the verifier is one this host recognises
    /// as never reaching a linker.
    DerivedNonLinking,
    /// No contract declaration, and the verifier is not on either list. The
    /// run may well link; nothing asked. Carries the verifier's first token so
    /// a reader can see what was not recognised without the whole command
    /// line, which can carry paths.
    VerifierUnrecognised { verifier: String },
    /// No verifier and no declaration, so there was nothing to derive from.
    /// Not folded into the others, because neither "derived" nor
    /// "unrecognised" is true of a run that declared nothing at all.
    NoVerifier,
}

impl LinkNotRequiredReason {
    /// The receipt's `reason` string. One owner, beside the state's.
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::DeclaredFalse => "declared_false",
            Self::DerivedNonLinking => "derived_non_linking",
            Self::VerifierUnrecognised { .. } => "verifier_unrecognised",
            Self::NoVerifier => "no_verifier",
        }
    }
}

impl LinkProbe {
    /// The receipt's `state` string. One owner, so the enum and the report
    /// cannot drift.
    pub(crate) fn state(&self) -> &'static str {
        match self {
            Self::NotRequired { .. } => "not_required",
            Self::Ready => "ready",
            Self::Unavailable { .. } => "link_unavailable",
            Self::Unmeasured { .. } => "unmeasured",
        }
    }
}

/// Build a trivial BINARY through the seam the run's own tools spawn through.
///
/// Not `std_command_for`, which is what the compile probe uses. That is the
/// whole point of bc#9079: the run's tools go through Harn's process seam,
/// which layers cwd enforcement, the rustc-wrapper policy and the workspace
/// environment on top, and a link decision taken through a different seam
/// cannot answer a question about the run.
///
/// `EnvMode::Replace` rather than an inheriting mode, and this is load-bearing
/// rather than tidiness. The inheriting modes refuse outright when no session
/// environment is installed, which is exactly the state a preflight runs in:
/// preparation has not started the run yet. A probe that always came back
/// `SessionEnvironmentMissing` would report `Unmeasured` on every host and
/// answer nothing while looking like it had. Replace starts from an empty
/// environment and this names what cargo needs, so the probe measures the
/// link rather than the absence of a session.
pub(crate) fn probe_link(
    project_root: &Path,
    run_policy: &harn_vm::orchestration::CapabilityPolicy,
    output_directory: Option<&Path>,
    withheld_environment: &[String],
    context: &BuildProbeContext<'_>,
) -> LinkProbe {
    // The run's own policy, unwidened, exactly as the compile probe does. A
    // link decision taken under a wider policy than the run's would pass here
    // and fail there, which is the failure this probe exists to prevent.
    harn_vm::orchestration::push_execution_policy(run_policy.clone());
    let _restore = PushedPolicy;

    // Inside the project root, for the same reason `probe_under` is: the run's
    // policy grants the project and does not always grant the user's temporary
    // tree, so a package written there would fail the probe on a grant rather
    // than on the linker and report a link refusal that never happened.
    let scratch = match tempfile::tempdir_in(project_root) {
        Ok(dir) => dir,
        Err(error) => {
            return LinkProbe::Unmeasured {
                reason: format!("could not create the link probe's package: {error}"),
            }
        }
    };
    let manifest = match link_scratch_manifest(scratch.path()) {
        Ok(path) => path,
        Err(error) => {
            return LinkProbe::Unmeasured {
                reason: format!("could not write the link probe's package: {error}"),
            }
        }
    };

    let stdout_path = scratch.path().join("probe.stdout");
    let stderr_path = scratch.path().join("probe.stderr");
    // `OutputCapture::File` attaches PRE-CREATED files; it does not create
    // them. Left to the spawner they come back as "No such file or directory",
    // which is a spawn failure and not a link verdict.
    for path in [&stdout_path, &stderr_path] {
        if let Err(error) = std::fs::File::create(path) {
            return LinkProbe::Unmeasured {
                reason: format!("could not create the link probe's output file: {error}"),
            };
        }
    }
    let mut env = context.environment.clone();
    env.retain(|name, _| !withheld_environment.contains(name));
    env.extend(harn_vm::process_sandbox::active_workspace_process_env());
    if let Some(directory) = output_directory {
        env.insert(
            "CARGO_TARGET_DIR".to_string(),
            directory.display().to_string(),
        );
    }
    // Carried only when the run's own builds are subject to it. A probe that
    // linked with different flags than the run would measure a different
    // build and report a verdict about it, which is the seam mismatch this
    // whole probe exists to close. That cuts both ways: a flag the session
    // environment withholds never reaches the run's cargo, so copying it from
    // the launcher would refuse a run over a linker override it would never
    // have seen. `withheld_environment` is the session-environment owner's
    // census, the same one the compile probe removes.
    for flags in ["RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS"] {
        if withheld_environment.iter().any(|name| name == flags) {
            continue;
        }
        if let Some(value) = context.environment.get(flags) {
            env.insert(flags.to_string(), value.clone());
        }
    }

    let spec = harn_hostlib::process::SpawnSpec {
        builtin: "burin_build_preflight_link_probe",
        program: "cargo".to_string(),
        args: vec![
            "build".to_string(),
            "--offline".to_string(),
            "--locked".to_string(),
            "--manifest-path".to_string(),
            manifest.display().to_string(),
        ],
        cwd: Some(project_root.to_path_buf()),
        env,
        env_remove: Vec::new(),
        env_mode: harn_hostlib::process::EnvMode::Replace,
        use_stdin: false,
        configure_process_group: true,
        owner_death: harn_hostlib::process::OwnerDeathPolicy::None,
        output_capture: harn_hostlib::process::OutputCapture::File {
            stdout_path: stdout_path.clone(),
            stderr_path: stderr_path.clone(),
        },
    };

    let started = context.runtime.started();
    // Spawning can itself measure a compiler wrapper under the sandbox.
    // Bound that work too, preserving the caller's cancellation and deadline.
    let _deadline = harn_vm::op_interrupt::with_deadline(Instant::now() + BUILD_PROBE_TIMEOUT);
    let timeout_reason = || {
        format!(
            "the link probe exceeded its {}s deadline after {}ms",
            BUILD_PROBE_TIMEOUT.as_secs(),
            context.runtime.elapsed(started).as_millis()
        )
    };
    let interrupted_reason = || {
        if context.runtime.elapsed(started) >= BUILD_PROBE_TIMEOUT {
            timeout_reason()
        } else {
            format!(
                "the link probe was interrupted after {}ms",
                context.runtime.elapsed(started).as_millis()
            )
        }
    };
    let mut handle = match context.runtime.spawner.spawn(spec) {
        Ok(handle) => handle,
        Err(error) => {
            return LinkProbe::Unmeasured {
                reason: if context.runtime.elapsed(started) >= BUILD_PROBE_TIMEOUT
                    || harn_vm::op_interrupt::requested()
                {
                    interrupted_reason()
                } else {
                    format!("the run's process seam would not spawn cargo: {error}")
                },
            }
        }
    };
    let status = match handle
        .wait_with_timeout(Some(BUILD_PROBE_TIMEOUT), &harn_vm::op_interrupt::requested)
    {
        Ok(harn_hostlib::process::WaitOutcome::Exited(status)) => {
            if harn_vm::op_interrupt::requested() {
                return LinkProbe::Unmeasured {
                    reason: interrupted_reason(),
                };
            }
            status
        }
        Ok(harn_hostlib::process::WaitOutcome::TimedOut(_)) => {
            return LinkProbe::Unmeasured {
                reason: timeout_reason(),
            };
        }
        Ok(harn_hostlib::process::WaitOutcome::Interrupted(_)) => {
            return LinkProbe::Unmeasured {
                reason: interrupted_reason(),
            };
        }
        Err(error) => {
            handle.killer().kill();
            return LinkProbe::Unmeasured {
                reason: format!("the link probe's cargo could not be waited on: {error}"),
            };
        }
    };
    // A signal is not a link refusal. `code == Some(0)` is the only success,
    // and a child killed by a signal reports what killed it rather than
    // blaming the linker for it.
    if status.code == Some(0) {
        return LinkProbe::Ready;
    }
    if let Some(signal) = status.signal {
        return LinkProbe::Unmeasured {
            reason: format!("the link probe's cargo was killed by signal {signal}"),
        };
    }

    let stderr = std::fs::read_to_string(&stderr_path).unwrap_or_default();
    LinkProbe::Unavailable {
        linker: named_linker(&stderr).unwrap_or_else(|| "the platform linker".to_string()),
        outcome: link_outcome(&stderr),
    }
}

/// The package the link probe builds: a BINARY, which is the difference from
/// the compile probe's library and the reason this probe exists.
fn link_scratch_manifest(dir: &Path) -> std::io::Result<std::path::PathBuf> {
    std::fs::create_dir_all(dir.join("src"))?;
    std::fs::write(
        dir.join("Cargo.toml"),
        "[package]\nname = \"burin-link-probe\"\nversion = \"0.0.0\"\nedition = \"2021\"\n\n[[bin]]\nname = \"burin-link-probe\"\npath = \"src/main.rs\"\n\n[workspace]\n",
    )?;
    std::fs::write(dir.join("src/main.rs"), "fn main() {}\n")?;
    std::fs::write(
        dir.join("Cargo.lock"),
        concat!(
            "# This file is automatically @generated by Cargo.\n",
            "# It is not intended for manual editing.\n",
            "version = 4\n",
            "\n",
            "[[package]]\n",
            "name = \"burin-link-probe\"\n",
            "version = \"0.0.0\"\n",
        ),
    )?;
    Ok(dir.join("Cargo.toml"))
}

/// The linker rustc named, so the refusal can say which program the run could
/// not reach rather than "linking failed".
fn named_linker(stderr: &str) -> Option<String> {
    let line = stderr.lines().find(|line| line.contains("linking with"))?;
    let after = line.split("linking with").nth(1)?;
    let mut parts = after.split('`');
    parts.next()?;
    let name = parts.next()?.trim();
    (!name.is_empty()).then(|| name.to_string())
}

/// What the link failed with, kept to the lines that say why.
///
/// `= note:` lines are dropped for the reason bc#9061 found: a linker's own
/// command line is on one, it names the build output directory, and carrying
/// it here would put that directory back into a refusal whose remedy is the
/// run's roots.
fn link_outcome(stderr: &str) -> String {
    let kept: Vec<&str> = stderr
        .lines()
        .filter(|line| !line.trim_start().starts_with("= note:"))
        .filter(|line| !line.trim().is_empty())
        .rev()
        .take(6)
        .collect();
    if kept.is_empty() {
        return "cargo failed without saying why".to_string();
    }
    kept.into_iter().rev().collect::<Vec<_>>().join("\n")
}
