//! What a Rust build in this project depends on before the run starts — the
//! compiler wrapper it will invoke and the directory it will write — answered
//! by Cargo itself.
//!
//! A verifier that runs `cargo test` does not invoke the compiler directly.
//! Cargo invokes whatever wrapper its configuration names, and that value comes
//! from the session's environment or the project's Cargo configuration rather
//! than from the command the model wrote. So the wrapper is a dependency of the run in
//! the same sense a toolchain is: fixed before the run starts, not a function
//! of what the model does.
//!
//! That distinction is why resolving it here does not weaken the read-root
//! registry's invariant. The registry refuses to derive a read surface from
//! command text because that is unauditable and order-dependent. A configured
//! wrapper is neither: it is the same for every command in the run.
//!
//! Resolving it matters because a wrapper that is absent is not a sandbox
//! problem that a grant can fix. `cargo` exits before compiling anything, the
//! run reports a suspended terminal, and the model calls that led there have
//! already been paid for. Naming it up front turns that into a refusal.
//!
//! # Why this asks Cargo instead of reading the configuration
//!
//! This module used to re-implement Cargo's resolution: the config keys, the
//! file names, the environment variables, the precedence between them. Three
//! rounds of review found ten defects in it, and every one was the same defect
//! — a rule of Cargo's that the re-implementation had not reproduced yet.
//! Measured against cargo 1.98.1 on 2026-09-20, the rules it was still missing
//! included the `CARGO_BUILD_RUSTC_WRAPPER` environment form, the walk from the
//! working directory up through every ancestor `.cargo` before `CARGO_HOME`,
//! the tie between `config` and `config.toml` in one directory, that the
//! underscored `build.rustc_wrapper` key is ignored entirely, and that a
//! whitespace-only value names a wrapper rather than disabling one. Finishing
//! the table would have fixed those five and left the next five to a fourth
//! round, because the list is Cargo's to change and not ours to know.
//!
//! So the resolution is Cargo's. The probe runs a real Cargo invocation from
//! the project directory and reads whether Cargo could execute the wrapper it
//! resolved. Every rule above is then obeyed by construction, including the
//! ones nobody here has read about, and a future Cargo that changes one is
//! followed rather than contradicted.
//!
//! The wrapper invocation is `cargo build --offline --locked` against a
//! throwaway `fn main() {}` crate in a uniquely named directory inside the
//! project root, run with the project root as the working directory. Each
//! part is load-bearing and each was measured:
//!
//! * The working directory is what Cargo's configuration walk is relative to,
//!   so running there is what makes the answer the project's answer.
//!   Verified: with a missing wrapper configured in the working directory's
//!   `.cargo/config.toml`, Cargo fails naming that wrapper, and with the same
//!   call after removing that config it exits 0.
//! * It COMPILES, and that is the contract. `cargo fetch` was the earlier
//!   shape and it was wrong: fetch reaches the wrapper only through Cargo's
//!   `rustc -vV` version probe, so a wrapper that answers `-vV` and refuses
//!   the first real compile passed the probe and killed the run after the
//!   model work. Measured with a wrapper that execs `-vV` and exits 42 on
//!   anything else: `fetch` exits 0, `build` exits 101 naming the wrapper and
//!   its exit status. `Ready` therefore means a crate compiled through the
//!   resolved wrapper, not that the wrapper can state a version.
//! * It applies to a containing Cargo project or an explicitly requested
//!   executable build. Other projects leave the compiler configuration alone
//!   and report that no compiler cache was required.
//! * `--offline` keeps it off the network and `--locked` holds Cargo to the
//!   lockfile written beside the manifest. The throwaway package has no
//!   dependencies, so there is nothing to resolve and a cold dependency cache
//!   cannot turn a healthy wrapper into a failure.
//! * The scratch directory is removed when the probe returns, including on an
//!   early return, so the project is left as it was. It lives inside the
//!   project rather than in the user's temporary tree because the probe runs
//!   confined (below), and the temporary tree is not something every run's
//!   policy grants, while the project root is the run's own workspace root.
//!   The build output, by contrast, goes where the RUN's output goes; see the
//!   next section.
//!
//! # Why the build output directory is measured, and where the build writes
//!
//! The output directory is a dependency of the run with the wrapper's exact
//! shape: fixed before the run starts, not a function of what the model does,
//! and fatal part way through a build rather than up front. bc#8865 reported
//! a run dying with "Operation not permitted" on an inherited
//! `CARGO_TARGET_DIR` outside the run's roots, while this probe answered
//! `Ready` because it built into a scratch directory of its own.
//!
//! The report was measured through `std_command_for`, which is this probe's
//! spawn seam and not the run's. The run's tools spawn through Harn's
//! process seam, and under a profile that enforces path scope that seam
//! gives every child a workspace-local toolchain cache with
//! `CARGO_TARGET_DIR` inside it, whatever the launching shell exported.
//! Measured on 2026-09-20 through the shipped headless binary on Linux under
//! Landlock (`app/tests/build_output_directory.rs`): the child held
//! `<workspace>/.harn-toolchain-cache/cargo-target` and its build succeeded.
//! So the dying run does not happen on the product path, and a probe that
//! measured the inherited directory would refuse a run that works — the
//! false refusal this module names as its worst outcome.
//!
//! What IS true is that the probe was measuring a different place from the
//! run, in a different environment, and saying nothing when that failed. So
//! the probe now takes the child's environment from Harn's owner of it (see
//! the next section), asks `cargo metadata --no-deps` where a build in that
//! environment goes, so the resolution rules stay Cargo's, and builds into a
//! uniquely named directory inside that directory: denied exactly where the
//! run would be denied, because the ceiling is a tree, and holding a build
//! lock of its own rather than queueing behind whatever else is compiling
//! there. A directory the run's own build cannot write — a read-only tree,
//! a full disk, a profile that relocates nothing pointed somewhere the
//! ceiling excludes — is the refusal, named out of Cargo's own words.
//!
//! # Why the probe runs in the child's environment
//!
//! The same argument as the confinement one, for the other half of what makes
//! a Cargo invocation the run's. Cargo resolves a wrapper from the process
//! environment and from configuration files under the working directory, and
//! the child session gets neither of this process's by default: it receives
//! only the names the host runtime declares, which is bc#8690's invariant, and
//! it runs in the project root.
//!
//! Measured on 2026-09-20 through the session-environment owner, with all four
//! forms set in the launcher: `RUSTC_WRAPPER` and `CARGO_BUILD_RUSTC_WRAPPER`
//! are dropped, while `CARGO_HOME`, `HOME` and `PATH` are admitted. So a
//! wrapper named in this process's environment reaches nothing, and a wrapper
//! named in a configuration file reaches the child through both routes the
//! file can be found by.
//!
//! An earlier probe read this process's environment, and refused a run over a
//! wrapper the run would never have resolved. That is a false refusal, and the
//! worst kind: preparation stopping a machine that works. The probe therefore
//! removes exactly the names the session owner reports as withheld, taken from
//! that owner rather than listed again here, and runs with the child's working
//! directory. If the product ever decides to admit wrapper variables, it
//! admits them at that owner and the probe follows without being edited.
//!
//! The consequence is worth stating plainly, because it is a change in what
//! this check can do: only a wrapper the child can actually resolve can refuse
//! a run, which in practice means one named in a Cargo configuration file.
//!
//! Withholding is half of the child's environment; the other half is what
//! Harn adds. Under a path-scoped profile Harn's process seam gives every
//! child a workspace-local `TMPDIR`, `HOME`, and toolchain cache, with
//! `CARGO_TARGET_DIR` inside it. The probe takes that from the same owner,
//! `active_workspace_process_env`, under the run's policy. Without it the
//! probe's linker wrote its temporary files to the launching shell's `/tmp`,
//! which a Landlock-confined child cannot, and every confined probe on such
//! a host failed at link time and reported `Unmeasured`: measured on
//! 2026-09-20 on Ubuntu under Landlock, where the same build in the run's
//! own environment succeeds.
//!
//! # Why the probe runs confined
//!
//! Asking Cargo is only worth anything if Cargo is asked the question the run
//! will ask. The run executes under the session's capability policy, so a
//! wrapper that sits outside that policy's roots is one Cargo can execute here
//! and cannot execute there: an unconfined probe answers `Ready` and the run
//! then dies mid-build with "Operation not permitted", which is the failure
//! this module exists to turn into a refusal.
//!
//! So the probe is pushed under the SAME policy the prepared run resolved and
//! spawns through Harn's process-sandbox seam, which is the one place that
//! knows how each platform attaches a ceiling to a child. A denied wrapper
//! then fails the probe exactly as it would fail the run, and the refusal
//! names the executable out of Cargo's own error rather than out of any path
//! reasoning of ours.
//!
//! The policy is the run's, unwidened. A probe that widened it to make room
//! for itself could answer `Ready` for a reach the run does not have, which
//! is the same wrong answer in a new place. Keeping the scratch and its build
//! output inside the project root, which is the run's own workspace root, is
//! what makes the unwidened policy sufficient.

use std::path::Path;

use crate::build_probe_runtime::{BuildProbeContext, CargoProbeError, BUILD_PROBE_TIMEOUT};
use crate::link_probe::{LinkNotRequiredReason, LinkProbe, LinkRequirement};

/// What Cargo says about the wrapper this project's configuration resolves to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum WrapperProbe {
    /// Cargo ran its version probe. Either no wrapper applies or the one that
    /// does is executable. Nothing to refuse.
    Ready,
    /// Cargo resolved a wrapper and could not execute it. This is the refusal
    /// case, and both fields are Cargo's own words: `command` is what it tried
    /// to run and `outcome` is how that ended, so the person is shown the
    /// strings Cargo shows them.
    ///
    /// `outcome` is carried because the command alone does not say what
    /// happened. "(never executed)" and "(exit status: 42)" are different
    /// problems with the same command: one wrapper is not there, the other is
    /// there and refusing.
    Unusable { command: String, outcome: String },
    /// Cargo resolved a wrapper that fails under the run's policy and works
    /// when one typed policy field, `allow_tcp_loopback`, is flipped on and
    /// nothing else changes.
    ///
    /// That is a controlled experiment with a single variable, not a guess
    /// about the wrapper. It is the only thing in this module that
    /// distinguishes "your compiler cache needs a local socket the run does
    /// not have" from "your wrapper is broken", and the difference matters
    /// because the first has a safe answer and the second does not.
    ///
    /// Nothing here matches a path, a product name, or a message. A wrapper
    /// that fails for any other reason stays `Unusable` and is still refused.
    NeedsLoopback { command: String, outcome: String },
    /// The probe could not answer. NOT the same as `Ready`, and deliberately
    /// carried rather than folded into it: Cargo may be absent, or may have
    /// failed for a reason that has nothing to do with wrappers, and in
    /// neither case has anything been learned about the wrapper. Reporting it
    /// as ready would be the arming failure this whole module exists to avoid,
    /// one level up.
    Unmeasured { reason: String },
}

/// Where Cargo will put this run's build output, and whether the run can
/// write there.
///
/// A second dependency of the run with the wrapper's exact shape: fixed
/// before the run starts, not a function of what the model does, and fatal
/// part way through a build rather than up front. Which directory that is
/// depends on the environment Harn gives the child, not on the launching
/// shell alone; see the module documentation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum OutputDirectoryProbe {
    /// Cargo named a directory and a build really wrote into it under the
    /// run's own confinement.
    Writable { directory: String },
    /// Cargo named a directory the run cannot write. This is the refusal
    /// case. `directory` is Cargo's own resolution, read out of `cargo
    /// metadata` rather than re-derived from the configuration rules here,
    /// and `outcome` is the words the build failed with.
    Unwritable { directory: String, outcome: String },
    /// The probe could not answer, for the same reasons and with the same
    /// contract as [`WrapperProbe::Unmeasured`]: nothing is declared, and the
    /// reason is carried so a host where this preflight can never fire is
    /// distinguishable from one where it fired and found nothing wrong.
    Unmeasured { reason: String },
}

/// Everything one preflight learned about the build this run depends on.
///
/// Both answers come out of confined Cargo invocations, because both
/// questions are "what did Cargo resolve for this project, and does it work
/// under the run's ceiling": the directory is asked of the project's own
/// workspace, and the wrapper is exercised by building a scratch package
/// inside that directory.
/// What this run did about the machine's compiler cache, stated so a run
/// never silently differs from its neighbour on the same machine.
///
/// A reader who sees only a green preflight cannot tell a run that used the
/// cache from one that quietly built without
/// it, and those two runs have different build times and different failure
/// modes. The receipt names which one happened, and on a refusal it names
/// both probes rather than only the last.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum CompilerCache {
    /// This project needs no Rust compiler preflight.
    NotRequired,
    /// The preflight left wrapper configuration unchanged. The wrapper probe
    /// reports readiness; later command applications report their own decisions.
    ConfigurationPreserved,
    /// A configured wrapper could not run under this run's ceiling, and the
    /// same build succeeded with all four wrapper spellings emptied. The run
    /// proceeds without the cache, and `first_outcome` is what the
    /// configured wrapper did.
    Neutralised { first_outcome: String },
    /// The configured wrapper failed, and emptying the four spellings did
    /// not help, so the failure is not the cache. Both outcomes are carried
    /// because a reader needs to know the second question was asked.
    Refused {
        first_outcome: String,
        neutralised_outcome: String,
    },
}

impl CompilerCache {
    /// The receipt's one line about the cache.
    pub(crate) fn receipt_line(&self) -> String {
        match self {
            Self::NotRequired => "compiler cache: not required for this project".to_string(),
            Self::ConfigurationPreserved => {
                "compiler cache: configuration preserved; use is not measured by preflight"
                    .to_string()
            }
            Self::Neutralised { first_outcome } => {
                format!("compiler cache: neutralised: {first_outcome}")
            }
            Self::Refused {
                first_outcome,
                neutralised_outcome,
            } => format!(
                "compiler cache: refused: configured wrapper {first_outcome}; \
                 with every wrapper variable emptied {neutralised_outcome}"
            ),
        }
    }

    /// Whether the run authority has to empty the four spellings for this
    /// run's children.
    pub(crate) fn neutralises(&self) -> bool {
        matches!(self, Self::Neutralised { .. })
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct BuildPreflight {
    pub(crate) wrapper: WrapperProbe,
    pub(crate) output_directory: OutputDirectoryProbe,
    /// What happened to the machine's compiler cache for this run.
    pub(crate) compiler_cache: CompilerCache,
    /// Whether this run can link an executable, when it said it needs one.
    pub(crate) link: LinkProbe,
}

/// Cargo's rendering of a command it ran, between backticks, on an error
/// line, but only when a wrapper is actually in it.
///
/// Cargo offers no structured output here, so this reads its prose, and it
/// keys on the shape of the command rather than on the wording around it.
/// Three messages carry the same fact, all captured from real runs on
/// 2026-09-20:
///
/// ```text
/// error: could not execute process `/nonexistent/w rustc -vV` (never executed)
/// error: process didn't exit successfully: `/real/wrapper /nonexistent/w rustc -vV` (exit status: 2)
/// process didn't exit successfully: `/w rustc --crate-name burin_wrapper_probe ...` (exit status: 42)
/// ```
///
/// The first is a wrapper that could not be spawned. The second is a wrapper
/// chain that ran and refused, which is what a missing WORKSPACE wrapper
/// looks like because Cargo passes it to the outer wrapper as an argument.
/// The third is a wrapper that answers the version probe and then refuses the
/// first real compile; keying on the version probe's `-vV` reported that one
/// as measured-clean, which is the whole reason this probe now compiles
/// something.
///
/// So the rule is positional rather than textual: whatever precedes the
/// `rustc` argument IS the wrapper chain. An empty prefix means Cargo failed
/// running rustc directly and no wrapper was involved, which is cargo or the
/// toolchain being broken rather than a wrapper finding, and reporting it as
/// one would block the run while blaming the wrong thing. A whitespace prefix
/// is kept: Cargo really does try to execute a wrapper named with spaces, so
/// that is a wrapper and a real refusal.
///
/// A future Cargo that stops printing the command at all makes this report
/// `Unmeasured` rather than `Ready`. That is the safe direction: the run
/// proceeds and the blind spot is named, instead of a refusal being lost.
fn failed_command(line: &str) -> Option<(&str, &str)> {
    let (_, rest) = line.split_once('`')?;
    let (command, outcome) = rest.split_once('`')?;
    // The compiler's own argument, located by byte offset rather than by
    // index, because a wrapper named with spaces has no token of its own and
    // an index would read it as no wrapper at all. Matched by file name, so a
    // wrapper whose own name contains "rustc" (this repository configures
    // one) is not mistaken for the compiler. Cargo names the compiler either
    // bare or as a full toolchain path.
    let mut searched = 0usize;
    for argument in command.split_whitespace() {
        let start = searched + command[searched..].find(argument)?;
        if std::path::Path::new(argument).file_name() == Some("rustc".as_ref()) {
            return (start > 0).then_some((command, outcome.trim()));
        }
        searched = start + argument.len();
    }
    None
}

/// Read Cargo's failure and decide whether it is about the wrapper.
fn classify(status_ok: bool, stderr: &str) -> WrapperProbe {
    if status_ok {
        return WrapperProbe::Ready;
    }
    if let Some((command, outcome)) = stderr.lines().find_map(failed_command) {
        return WrapperProbe::Unusable {
            command: command.to_string(),
            outcome: outcome.to_string(),
        };
    }
    WrapperProbe::Unmeasured {
        reason: unmeasured_reason(stderr),
    }
}

/// Cargo's first real sentence, for the cases where nothing more specific was
/// recognized.
fn first_line(stderr: &str) -> &str {
    stderr
        .lines()
        .find(|line| !line.trim().is_empty())
        .unwrap_or("cargo failed without a message")
}

/// The line a reader needs when cargo failed for a reason the probe cannot
/// attribute to the wrapper.
///
/// Cargo prints progress before it prints failure, so the first non-empty
/// line of a failed compile is `Compiling <crate>`, which names nothing and
/// reads as if the probe simply stopped. Measured on the hosted 8 vCPU pool
/// on 2026-09-20: this probe reported exactly
/// `   Compiling burin-wrapper-probe v0.0.0 (...)` as its whole reason, and
/// cargo's own error, printed a few lines lower, never reached the caller,
/// so a red positive control could not be attributed at all.
///
/// Cargo's error prose and its `Caused by` detail carry different halves of
/// the fact: the error names what failed to build and the detail names the
/// process and how it died, including a signal. Both are kept when both are
/// present. The first non-empty line remains the fallback, because a future
/// cargo that words things differently should still say something.
fn unmeasured_reason(stderr: &str) -> String {
    let error = stderr
        .lines()
        .map(str::trim)
        .find(|line| line.starts_with("error"));
    let detail = stderr
        .lines()
        .map(str::trim)
        .find(|line| line.contains("didn't exit successfully") || line.contains("(signal:"));
    match (error, detail) {
        (Some(error), Some(detail)) if error != detail => format!("{error}; {detail}"),
        (Some(line), _) | (None, Some(line)) => line.to_string(),
        (None, None) => first_line(stderr).to_string(),
    }
}

/// Cargo's failure to use the build output directory, recognized by the
/// directory appearing in the message rather than by Cargo's wording.
///
/// The probe builds into a uniquely named directory it created INSIDE the
/// directory the run resolved, so any line naming that path is about the
/// output tree and can be nothing else. Two of Cargo's own lines come back:
/// the one that names the path and the last one, which is where the cause
/// lands. Captured from a real run:
///
/// ```text
/// error: failed to open: /elsewhere/target/burin-preflight-Ab3/debug/.cargo-lock
///
/// Caused by:
///   Operation not permitted (os error 1)
/// ```
///
/// A future Cargo that stops naming the path makes this report `Unmeasured`,
/// the same safe direction the wrapper reader takes.
fn failed_output_directory(stderr: &str, probe_output: &str) -> Option<String> {
    let named = stderr
        .lines()
        // A `= note:` line is cargo quoting a command it ran, not reporting a
        // filesystem failure. The linker's command line names the build output
        // directory in several arguments, so a link failure matched here and
        // was reported as the directory being unwritable. Measured on this Mac
        // on 2026-09-21: a run that could compile and not link was refused with
        // "point CARGO_TARGET_DIR somewhere else", which would not have helped
        // (bc#9061). The probe no longer links, and a quoted command is not
        // evidence about a directory whether or not it does.
        .filter(|line| !line.trim_start().starts_with("= note:"))
        .find(|line| line.contains(probe_output))?;
    let named = named.trim();
    let last = stderr
        .lines()
        .rev()
        .find(|line| !line.trim().is_empty())
        .map(str::trim);
    Some(match last {
        Some(last) if last != named => format!("{named}; {last}"),
        _ => named.to_string(),
    })
}

/// The build output directory Cargo resolves for this project, from Cargo.
///
/// `cargo metadata --no-deps` reports `target_directory` without creating the
/// directory and without taking the build lock on it. Measured against cargo
/// 1.98.1 on 2026-09-20: with `CARGO_TARGET_DIR=/unwritable-root/tgt` it
/// exits 0, reports that path, and `/unwritable-root` is not created.
///
/// It is asked against the probe's own scratch manifest rather than the
/// project's, because a project root is frequently not a Cargo package at all
/// — this repository's own is not, its workspace being `crates/burin-tui` —
/// and a `cargo metadata` that cannot find a manifest measures nothing for
/// every such run. The working directory is still the project's, and that is
/// what decides the answer in the only case that can refuse a run: a
/// directory somebody SET, through `CARGO_TARGET_DIR` in the child's
/// environment or `build.target-dir` in the configuration walk rooted at the
/// working directory. Verified on 2026-09-20 that `build.target-dir` in the
/// working directory's `.cargo/config.toml` is reported even when the
/// manifest lives elsewhere. With nothing set, Cargo answers the manifest's
/// own `target`, which sits inside the project root exactly as the run's
/// default does.
fn output_directory_from_metadata(stdout: &[u8]) -> Result<String, String> {
    let metadata: serde_json::Value = serde_json::from_slice(stdout)
        .map_err(|error| format!("cargo's metadata could not be read: {error}"))?;
    metadata
        .get("target_directory")
        .and_then(serde_json::Value::as_str)
        .map(str::to_string)
        .ok_or_else(|| "cargo's metadata did not name a build output directory".to_string())
}

/// Every environment variable Cargo reads to find a compiler wrapper.
///
/// All four, because Cargo resolves a wrapper from any of them and reading
/// only the two common spellings leaves a run that still inherits one. An
/// EMPTY value is Cargo's own way to say "no wrapper", and it beats a wrapper
/// named in a configuration file, which is why clearing these is enough to
/// build without one. Measured against cargo 1.98.1 on 2026-09-21.
pub(crate) const WRAPPER_DISABLE_ENV: [&str; 4] = [
    "RUSTC_WRAPPER",
    "CARGO_BUILD_RUSTC_WRAPPER",
    "RUSTC_WORKSPACE_WRAPPER",
    "CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER",
];

/// One confined Cargo invocation, in the environment and working directory
/// the run's own children get.
///
/// `disable_wrapper` empties the four wrapper spellings on this child alone.
/// It is how the second probe asks "would this build without the cache", and
/// it deliberately does not touch this process: nothing is decided yet when
/// the question is asked.
fn confined_cargo(
    args: &[&str],
    project_root: &Path,
    output_directory: Option<&Path>,
    withheld_environment: &[String],
    disable_wrapper: bool,
    context: &BuildProbeContext<'_>,
) -> Result<std::process::Output, String> {
    let args: Vec<String> = args.iter().map(|arg| (*arg).to_string()).collect();
    // Through Harn's seam, not `Command::new`: this is the one place that
    // knows how each platform attaches the active ceiling to a child, and
    // using it is what makes the probe's answer the run's answer.
    let mut command = harn_vm::process_sandbox::std_command_for("cargo", &args)
        .map_err(|error| format!("could not build a confined cargo invocation: {error:?}"))?;
    command.env_clear().envs(context.environment);
    // The environment the CHILD will hold, not the one this process happens
    // to have. `withheld_environment` is the session-environment owner's own
    // census of what the launcher holds and the child will not, so removing
    // exactly those names leaves the probe seeing what the run will see.
    //
    // This is load-bearing rather than tidy. Measured on 2026-09-20,
    // `RUSTC_WRAPPER` and `CARGO_BUILD_RUSTC_WRAPPER` are dropped while
    // `CARGO_HOME`, `HOME`, `PATH` and `CARGO_TARGET_DIR` are admitted. So a
    // wrapper named by an environment variable never reaches the child at all,
    // and refusing a run over one is a refusal of something that would not
    // have happened.
    for name in withheld_environment {
        command.env_remove(name);
    }
    // The other half of the child's environment: what Harn ADDS. Under a
    // profile that enforces path scope, Harn's process seam hands every
    // child a workspace-local `TMPDIR`, `HOME`, and toolchain cache — and
    // `CARGO_TARGET_DIR` inside it — so a confined build never writes
    // outside the workspace whatever the launching shell exported. This is
    // taken from Harn's owner of that rule, under the policy pushed above,
    // rather than re-derived here, and it is what makes an inherited
    // `CARGO_TARGET_DIR` irrelevant to a confined run: the run's cargo never
    // sees it. Measured on 2026-09-20 through the shipped headless binary on
    // Linux under Landlock, with `CARGO_TARGET_DIR` exported to a directory
    // outside the workspace: the run's child held
    // `<workspace>/.harn-toolchain-cache/cargo-target`, and its build
    // succeeded. A probe without this environment measured the launching
    // shell's directory instead, and would have refused that run.
    //
    // The build's own `CARGO_TARGET_DIR` below is set after, so it wins, the
    // same order Harn's seam uses for a caller-set key.
    for (name, value) in harn_vm::process_sandbox::active_workspace_process_env() {
        command.env(name, value);
    }
    // After Harn's additions, so an empty value cannot be overwritten by one
    // of them, and before the working directory is set, which is what makes
    // Cargo read the project's configuration at all. An empty value here also
    // defeats a wrapper this project's own `config.toml` names.
    if disable_wrapper {
        for name in WRAPPER_DISABLE_ENV {
            command.env(name, "");
        }
    }
    // The project directory is the whole point: Cargo's configuration walk
    // starts here, so this is what makes the answer the project's.
    command.current_dir(project_root);
    if let Some(directory) = output_directory {
        command.env("CARGO_TARGET_DIR", directory);
    }
    let started = context.runtime.started();
    let step = format!(
        "compiler probe cargo {}",
        args.first().map(String::as_str).unwrap_or("command")
    );
    context
        .runtime
        .cargo
        .run(command, BUILD_PROBE_TIMEOUT)
        .map_err(|error| match error {
            CargoProbeError::TimedOut => format!(
                "{step} exceeded its {}s deadline after {}ms",
                BUILD_PROBE_TIMEOUT.as_secs(),
                context.runtime.elapsed(started).as_millis()
            ),
            CargoProbeError::Interrupted => format!(
                "{step} was interrupted after {}ms",
                context.runtime.elapsed(started).as_millis()
            ),
            CargoProbeError::Failed(error) => format!("could not run {step}: {error}"),
        })
}

/// Neither question was reached, for one shared reason.
fn unmeasured(reason: String) -> BuildPreflight {
    BuildPreflight {
        wrapper: WrapperProbe::Unmeasured {
            reason: reason.clone(),
        },
        output_directory: OutputDirectoryProbe::Unmeasured { reason },
        compiler_cache: CompilerCache::ConfigurationPreserved,
        // Set by the owning entry point when the run declares it needs
        // an executable; nothing is linked otherwise (#9079).
        link: LinkProbe::NotRequired {
            reason: LinkNotRequiredReason::NoVerifier,
        },
    }
}

/// The throwaway package the probe resolves against.
///
/// It has no dependencies on purpose, so `--offline` cannot fail for a reason
/// unrelated to the wrapper.
///
/// `[workspace]` makes it its own workspace root. Without that, cargo refuses
/// a manifest sitting inside another workspace's directory that is not one of
/// its members, and the probe would fail on its own scratch file for every
/// project that is a workspace.
fn scratch_manifest(dir: &Path) -> std::io::Result<std::path::PathBuf> {
    std::fs::create_dir_all(dir.join("src"))?;
    std::fs::write(
        dir.join("Cargo.toml"),
        "[package]\nname = \"burin-wrapper-probe\"\nversion = \"0.0.0\"\nedition = \"2021\"\n\n[lib]\npath = \"src/lib.rs\"\n\n[workspace]\n",
    )?;
    // A LIBRARY, not a binary, so the probe compiles and never links.
    //
    // A binary made cargo invoke the platform linker, and the linker is a
    // program outside the run's roots. Measured on this Mac on 2026-09-21
    // through the shipped headless binary under the confined default: the
    // compile succeeded and `cc` then failed, which refused a run that was
    // never going to link anything. Worse, the linker's command line names
    // the build output directory, so the failure was read as the output
    // directory being unwritable and the person was told to move it.
    //
    // Compiling still answers the question this probe exists for. A wrapper
    // that passes `rustc -vV` and fails the first real compile is caught by
    // compiling ANY crate through it; the linker was never part of that
    // finding (bc#9061).
    std::fs::write(dir.join("src/lib.rs"), "pub fn probe() {}\n")?;
    // Written here, by the host, rather than by cargo, and `--locked` then
    // holds cargo to it. One less thing the confined child has to write, and
    // one less way the probe can fail on its own bookkeeping rather than on
    // the wrapper.
    //
    // This is the lockfile cargo generates for a package with no
    // dependencies, captured from cargo 1.95.0. A cargo too old to read the
    // format refuses the invocation, which reports `Unmeasured` and blocks
    // nothing.
    std::fs::write(
        dir.join("Cargo.lock"),
        concat!(
            "# This file is automatically @generated by Cargo.\n",
            "# It is not intended for manual editing.\n",
            "version = 4\n",
            "\n",
            "[[package]]\n",
            "name = \"burin-wrapper-probe\"\n",
            "version = \"0.0.0\"\n",
        ),
    )?;
    Ok(dir.join("Cargo.toml"))
}

/// Restores the surrounding policy when dropped, so an early return from the
/// probe cannot leave the run's thread holding the probe's scope.
pub(crate) struct PushedPolicy;

impl Drop for PushedPolicy {
    fn drop(&mut self) {
        harn_vm::orchestration::pop_execution_policy();
    }
}

/// Ask Cargo what this project's build depends on, under the confinement the
/// run will use: the compiler wrapper it resolves, and the output directory
/// it will write.
/// Ask what this run's build depends on, and answer what the run will do
/// about it.
///
/// Two questions, in this order, because the second only makes sense once the
/// first has failed.
///
/// First, the configured wrapper, exactly as before: probed under the run's
/// own ceiling, with the loopback experiment that tells a compiler cache
/// needing a local socket apart from a broken wrapper. That chain is
/// untouched, which is what keeps #8847's refusal and #8874's diagnostic
/// meaning what they meant, and it is the only thing here that proves the
/// probe runs confined at all.
///
/// Second, and only on a refusal: would this build succeed with all four
/// wrapper spellings emptied? A run does not need the machine's compiler
/// cache, so a cache that cannot run under the run's ceiling is a reason to
/// build without it rather than a reason to refuse. If that second build
/// works the run proceeds, the cache is reported neutralised, and the
/// configured wrapper's own outcome is carried so the person can see why.
/// If it still fails, the failure was never the cache, the first verdict
/// stands, and the receipt names both probes.
pub(crate) fn preflight_for_project(
    project_root: &Path,
    run_policy: &harn_vm::orchestration::CapabilityPolicy,
    withheld_environment: &[String],
    link_requirement: &LinkRequirement,
    context: &BuildProbeContext<'_>,
) -> BuildPreflight {
    let may_build_rust = project_root.ancestors().any(|directory| {
        match std::fs::metadata(directory.join("Cargo.toml")) {
            Ok(_) => true,
            Err(error) => error.kind() != std::io::ErrorKind::NotFound,
        }
    });
    if !may_build_rust && !matches!(link_requirement, LinkRequirement::Required) {
        let mut skipped = unmeasured(
            "no Cargo.toml at or above the project root and no executable build requested"
                .to_string(),
        );
        skipped.compiler_cache = CompilerCache::NotRequired;
        return skipped;
    }
    probe_build_preflight_in(project_root, run_policy, withheld_environment, context)
}

#[cfg(test)]
pub(crate) fn probe_build_preflight(
    project_root: &Path,
    run_policy: &harn_vm::orchestration::CapabilityPolicy,
    withheld_environment: &[String],
) -> BuildPreflight {
    let environment = std::env::vars().collect();
    let runtime = crate::build_probe_runtime::BuildProbeRuntime::default();
    probe_build_preflight_in(
        project_root,
        run_policy,
        withheld_environment,
        &BuildProbeContext {
            environment: &environment,
            runtime: &runtime,
        },
    )
}

fn probe_build_preflight_in(
    project_root: &Path,
    run_policy: &harn_vm::orchestration::CapabilityPolicy,
    withheld_environment: &[String],
    context: &BuildProbeContext<'_>,
) -> BuildPreflight {
    let configured =
        configured_wrapper_verdict(project_root, run_policy, withheld_environment, context);
    let first_outcome = match &configured.wrapper {
        WrapperProbe::Unusable { command, outcome }
        | WrapperProbe::NeedsLoopback { command, outcome } => format!("`{command}` {outcome}"),
        // Ready, or nothing was learned. Neither is a reason to ask a second
        // question, and answering one for an unmeasured probe would be the
        // arming failure this module exists to avoid.
        _ => return configured,
    };

    let neutralised = probe_under(
        project_root,
        run_policy,
        withheld_environment,
        true,
        context,
    );
    match neutralised.wrapper {
        WrapperProbe::Ready => BuildPreflight {
            compiler_cache: CompilerCache::Neutralised { first_outcome },
            // The neutralised probe is the one that built, so it is the one
            // that measured the output directory; the first stopped short.
            ..neutralised
        },
        // Still failing without any wrapper, or the second probe learned
        // nothing. The first answer stands and the run is refused on it.
        ref still => BuildPreflight {
            compiler_cache: CompilerCache::Refused {
                first_outcome,
                neutralised_outcome: match still {
                    WrapperProbe::Unusable { command, outcome }
                    | WrapperProbe::NeedsLoopback { command, outcome } => {
                        format!("`{command}` {outcome}")
                    }
                    WrapperProbe::Unmeasured { reason } => {
                        format!("the probe answered nothing: {reason}")
                    }
                    WrapperProbe::Ready => unreachable!("handled above"),
                },
            },
            ..configured
        },
    }
}

fn configured_wrapper_verdict(
    project_root: &Path,
    run_policy: &harn_vm::orchestration::CapabilityPolicy,
    withheld_environment: &[String],
    context: &BuildProbeContext<'_>,
) -> BuildPreflight {
    let under_run_policy = probe_under(
        project_root,
        run_policy,
        withheld_environment,
        false,
        context,
    );
    let WrapperProbe::Unusable { command, outcome } = &under_run_policy.wrapper else {
        // Ready, or unmeasured, or already something the run policy cannot
        // explain. Only a refusal is worth a second question.
        return under_run_policy;
    };

    // One field, nothing else. `allow_tcp_loopback` is the typed grant for a
    // confined child binding and connecting TCP loopback sockets, so a probe
    // that fails without it and passes with it has been stopped by exactly
    // that and by nothing we had to recognise.
    //
    // The grant lives on this second probe and never on the run. A compiler
    // cache is a program the person configured, and letting it open a local
    // socket for one version probe during preparation is the price of
    // knowing whether the run can proceed without it. The run itself keeps
    // the policy it had.
    let mut with_loopback = run_policy.clone();
    if with_loopback.process_sandbox.allow_tcp_loopback {
        // Already granted, so the experiment has no variable to flip and the
        // refusal is not about loopback.
        return under_run_policy;
    }
    with_loopback.process_sandbox.allow_tcp_loopback = true;

    match probe_under(
        project_root,
        &with_loopback,
        withheld_environment,
        false,
        context,
    ) {
        BuildPreflight {
            wrapper: WrapperProbe::Ready,
            output_directory,
            ..
        } => BuildPreflight {
            wrapper: WrapperProbe::NeedsLoopback {
                command: command.clone(),
                outcome: outcome.clone(),
            },
            // The second probe got past the wrapper and built, so it is the
            // one that measured the directory; the first stopped short of it.
            output_directory,
            compiler_cache: CompilerCache::ConfigurationPreserved,
            // Set by the owning entry point when the run declares it needs
            // an executable; nothing is linked otherwise (#9079).
            link: LinkProbe::NotRequired {
                reason: LinkNotRequiredReason::NoVerifier,
            },
        },
        // Still broken with the socket, or the second probe learned nothing.
        // Either way the first answer stands and the run is refused.
        _ => under_run_policy,
    }
}

/// One probe, under exactly the policy handed in.
fn probe_under(
    project_root: &Path,
    run_policy: &harn_vm::orchestration::CapabilityPolicy,
    withheld_environment: &[String],
    disable_wrapper: bool,
    context: &BuildProbeContext<'_>,
) -> BuildPreflight {
    // Inside the project root, not in the user's temporary tree. The probe
    // runs under the run's own policy, and that policy grants the project;
    // it does not always grant the temporary tree, and a manifest the run
    // cannot read makes the probe measure nothing at all. The directory is
    // uniquely named and removed when this function returns.
    let scratch = match tempfile::tempdir_in(project_root) {
        Ok(scratch) => scratch,
        Err(error) => {
            return unmeasured(format!(
                "could not create a scratch directory for the probe: {error}"
            ))
        }
    };
    let manifest = match scratch_manifest(scratch.path()) {
        Ok(manifest) => manifest,
        Err(error) => return unmeasured(format!("could not write the probe manifest: {error}")),
    };
    let manifest = manifest.to_string_lossy().into_owned();

    // The run's own policy, unwidened. The probe reads its scratch manifest
    // and writes nothing, so it needs no grant of its own and cannot be more
    // permissive than the run it is predicting.
    harn_vm::orchestration::push_execution_policy(run_policy.clone());
    let _restore = PushedPolicy;

    // Which directory first, because the build below has to be pointed at it
    // and because a run that cannot write there never reaches a compiler at
    // all.
    //
    // Asked of the PROJECT's workspace, not of the scratch package. The
    // output directory is a property of the workspace cargo resolves from
    // the run's working directory, and the scratch is a workspace of its
    // own, so the scratch's answer is `<scratch>/target` whenever nothing in
    // the environment or the project's configuration overrides it. Under a
    // path-scoped profile Harn's `CARGO_TARGET_DIR` overrides both alike;
    // unconfined, the two answers differ, and the review of bc#8910
    // measured exactly that: `<project>/target` for the project and
    // `<project>/.probe/target` for the scratch.
    let directory = match confined_cargo(
        &["locate-project", "--workspace", "--message-format", "plain"],
        project_root,
        None,
        withheld_environment,
        disable_wrapper,
        context,
    ) {
        Ok(output) if output.status.success() => {
            let workspace_manifest = String::from_utf8_lossy(&output.stdout).trim().to_string();
            match confined_cargo(
                &[
                    "metadata",
                    "--no-deps",
                    "--format-version",
                    "1",
                    "--offline",
                    "--manifest-path",
                    &workspace_manifest,
                ],
                project_root,
                None,
                withheld_environment,
                disable_wrapper,
                context,
            ) {
                Ok(output) if output.status.success() => {
                    match output_directory_from_metadata(&output.stdout) {
                        Ok(directory) => Some(directory),
                        Err(reason) => return unmeasured(reason),
                    }
                }
                Ok(output) => {
                    return unmeasured(format!(
                        "cargo could not say where this project builds: {}",
                        first_line(&String::from_utf8_lossy(&output.stderr))
                    ))
                }
                Err(reason) => return unmeasured(reason),
            }
        }
        // No Cargo workspace above the run's working directory: the run has
        // no Rust build output directory, so there is nothing to measure and
        // nothing to refuse. The wrapper is still worth asking about, and
        // the scratch builds in a directory of its own.
        Ok(_) => None,
        Err(reason) => return unmeasured(reason),
    };
    let no_workspace = || OutputDirectoryProbe::Unmeasured {
        reason: "no Cargo workspace contains this project, so it has no build output directory"
            .to_string(),
    };

    // The build output goes into a uniquely named directory INSIDE the one
    // the run resolved, rather than into that directory itself. Both choices
    // are load-bearing.
    //
    // Inside it, because that is the question the run will ask: the ceiling
    // is a tree, so a write one level down is denied exactly when a write at
    // the top is, and a probe that kept its output somewhere else answered
    // `Ready` for a run that then died on the directory it really used. That
    // was this module's own blind spot (bc#8865).
    //
    // Not the directory itself, because Cargo takes a build lock on it. A
    // preflight that blocks behind whatever else is compiling in a shared
    // tree is a preflight that hangs the product, and the lock is per output
    // directory, so a directory of the probe's own has one of its own. The
    // name says whose it is, and it is removed when this function returns.
    //
    // Creating the resolved directory when it does not exist is this
    // process's own write, not the confined child's, and it is deliberate:
    // the run's first build would create it too, so a probe that refused to
    // would measure a directory the run never has. A refused run can
    // therefore leave an empty directory where it was pointed, which is what
    // the person asked for by pointing it there.
    let probe_parent = directory
        .clone()
        .unwrap_or_else(|| scratch.path().join("target").to_string_lossy().into_owned());
    let probe_output = match std::fs::create_dir_all(&probe_parent).and_then(|()| {
        tempfile::Builder::new()
            .prefix("burin-preflight-")
            .tempdir_in(&probe_parent)
    }) {
        Ok(probe_output) => probe_output,
        Err(error) => {
            // Not `Unmeasured`: the directory the run is going to build in
            // could not be made at all, which is the finding rather than the
            // absence of one. The wrapper stays unmeasured because nothing
            // about it was learned.
            return BuildPreflight {
                wrapper: WrapperProbe::Unmeasured {
                    reason: format!("cargo never ran: the build output directory {probe_parent} could not be prepared: {error}"),
                },
                output_directory: match directory {
                    Some(directory) => OutputDirectoryProbe::Unwritable {
                        directory,
                        outcome: error.to_string(),
                    },
                    None => no_workspace(),
                },
                compiler_cache: CompilerCache::ConfigurationPreserved,
                // Set by the owning entry point when the run declares it needs
                // an executable; nothing is linked otherwise (#9079).
                link: LinkProbe::NotRequired {
                reason: LinkNotRequiredReason::NoVerifier,
            },
            };
        }
    };
    let probe_output_text = probe_output.path().to_string_lossy().into_owned();

    let output = match confined_cargo(
        &[
            "build",
            "--offline",
            "--locked",
            "--manifest-path",
            &manifest,
        ],
        project_root,
        Some(probe_output.path()),
        withheld_environment,
        disable_wrapper,
        context,
    ) {
        Ok(output) => output,
        Err(reason) => return unmeasured(reason),
    };
    let stderr = String::from_utf8_lossy(&output.stderr);
    if output.status.success() {
        return BuildPreflight {
            wrapper: WrapperProbe::Ready,
            output_directory: match directory {
                Some(directory) => OutputDirectoryProbe::Writable { directory },
                None => no_workspace(),
            },
            compiler_cache: CompilerCache::ConfigurationPreserved,
            // Set by the owning entry point when the run declares it needs
            // an executable; nothing is linked otherwise (#9079).
            link: LinkProbe::NotRequired {
                reason: LinkNotRequiredReason::NoVerifier,
            },
        };
    }

    // Order matters, and this way round. Cargo runs the compiler's version
    // probe, through the wrapper, BEFORE it creates the output directory:
    // measured on 2026-09-20 against a wrapper that fails `-vV` and an
    // output directory outside the roots, cargo reports only the wrapper.
    // So a wrapper failure says nothing about the directory, and the
    // directory is reported unmeasured rather than as either verdict. The
    // wrapper reader also has to run first because a rustc command line
    // carries the output path in its `--out-dir` argument, and a wrapper
    // that refused a real compile would otherwise be read as a directory
    // finding and blame the wrong thing.
    let wrapper = classify(false, &stderr);
    if matches!(wrapper, WrapperProbe::Unusable { .. }) {
        return BuildPreflight {
            wrapper,
            output_directory: OutputDirectoryProbe::Unmeasured {
                reason: "cargo failed on the compiler wrapper before it reached the build \
                         output directory"
                    .to_string(),
            },
            compiler_cache: CompilerCache::ConfigurationPreserved,
            // Set by the owning entry point when the run declares it needs
            // an executable; nothing is linked otherwise (#9079).
            link: LinkProbe::NotRequired {
                reason: LinkNotRequiredReason::NoVerifier,
            },
        };
    }
    match failed_output_directory(&stderr, &probe_output_text) {
        Some(outcome) => BuildPreflight {
            wrapper: WrapperProbe::Unmeasured {
                reason: format!("cargo never reached the compiler: {outcome}"),
            },
            output_directory: match directory {
                Some(directory) => OutputDirectoryProbe::Unwritable { directory, outcome },
                None => no_workspace(),
            },
            compiler_cache: CompilerCache::ConfigurationPreserved,
            // Set by the owning entry point when the run declares it needs
            // an executable; nothing is linked otherwise (#9079).
            link: LinkProbe::NotRequired {
                reason: LinkNotRequiredReason::NoVerifier,
            },
        },
        None => BuildPreflight {
            wrapper,
            output_directory: OutputDirectoryProbe::Unmeasured {
                reason: unmeasured_reason(&stderr),
            },
            compiler_cache: CompilerCache::ConfigurationPreserved,
            // Set by the owning entry point when the run declares it needs
            // an executable; nothing is linked otherwise (#9079).
            link: LinkProbe::NotRequired {
                reason: LinkNotRequiredReason::NoVerifier,
            },
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_successful_probe_is_ready() {
        assert_eq!(classify(true, ""), WrapperProbe::Ready);
    }

    /// Shape one: the wrapper could not be spawned at all.
    #[test]
    fn a_wrapper_that_cannot_be_spawned_is_named_verbatim() {
        let stderr = "error: could not execute process `/nonexistent/wrapper-x rustc -vV` \
                      (never executed)\n";
        assert_eq!(
            classify(false, stderr),
            WrapperProbe::Unusable {
                command: "/nonexistent/wrapper-x rustc -vV".to_string(),
                outcome: "(never executed)".to_string(),
            }
        );
    }

    /// Shape two, and the one a narrower reader missed: a missing WORKSPACE
    /// wrapper is passed to the outer wrapper as an argument, so the chain
    /// runs and exits non-zero rather than failing to start. Captured from a
    /// real run.
    #[test]
    fn a_wrapper_chain_that_runs_and_fails_is_also_unusable() {
        let stderr = "error: process didn't exit successfully:                       `/real/wrapper.sh /nonexistent/ws-wrapper rustc -vV` (exit status: 2)\n";
        assert_eq!(
            classify(false, stderr),
            WrapperProbe::Unusable {
                command: "/real/wrapper.sh /nonexistent/ws-wrapper rustc -vV".to_string(),
                outcome: "(exit status: 2)".to_string(),
            }
        );
    }

    /// Cargo does NOT treat a whitespace-only value as a disable: it tries to
    /// execute a wrapper whose name is spaces. Captured from a real run.
    #[test]
    fn a_whitespace_wrapper_is_reported_as_the_wrapper_cargo_tried_to_run() {
        let stderr = "error: could not execute process `    rustc -vV` (never executed)\n";
        assert_eq!(
            classify(false, stderr),
            WrapperProbe::Unusable {
                command: "    rustc -vV".to_string(),
                outcome: "(never executed)".to_string(),
            }
        );
    }

    /// Shape three, and the reason this probe compiles rather than fetches: a
    /// wrapper that answers the version probe and refuses the first real
    /// compile. Captured from a real run against a wrapper that execs `-vV`
    /// and exits 42 on anything else; `cargo fetch` exited 0 against the same
    /// wrapper.
    #[test]
    fn a_wrapper_that_refuses_the_real_compile_is_unusable() {
        let stderr = "  process didn't exit successfully: `/w/wrapper.sh rustc --crate-name \
                      burin_wrapper_probe --edition=2021 src/main.rs` (exit status: 42)\n";
        let WrapperProbe::Unusable { command, outcome } = classify(false, stderr) else {
            panic!("a wrapper that refuses a real compile must be unusable");
        };
        assert!(
            command.starts_with("/w/wrapper.sh rustc --crate-name"),
            "the refusal must name the chain cargo ran, got {command}"
        );
        assert_eq!(outcome, "(exit status: 42)");
    }

    /// The arming case. A failure that says nothing about the version probe
    /// must not read as a healthy wrapper.
    #[test]
    fn an_unrelated_cargo_failure_is_unmeasured_rather_than_ready() {
        let probe = classify(false, "error: no such subcommand: `fetch`\n");
        assert!(
            matches!(probe, WrapperProbe::Unmeasured { .. }),
            "an unrelated failure must be unmeasured, got {probe:?}"
        );
    }

    /// A backticked command that is not the version probe is somebody else's
    /// failure, and naming it would put the wrong binary in the refusal.
    #[test]
    fn a_failure_naming_a_different_command_is_unmeasured() {
        let stderr = "error: could not execute process `/usr/bin/git rev-parse` (never executed)\n";
        let probe = classify(false, stderr);
        assert!(
            matches!(probe, WrapperProbe::Unmeasured { .. }),
            "a non-version-probe failure must be unmeasured, got {probe:?}"
        );
    }

    /// The reason must name why cargo failed, not what it was doing when it
    /// started. Captured from the hosted 8 vCPU pool on 2026-09-20, where
    /// this exact stderr reported `Compiling burin-wrapper-probe` as the
    /// whole reason and the killed compiler never appeared.
    #[test]
    fn an_unattributable_compile_failure_names_the_error_not_the_progress() {
        let stderr = concat!(
            "   Compiling burin-wrapper-probe v0.0.0 (/tmp/.tmpBXa5NB/.tmpRgrKeK)\n",
            "error: could not compile `burin-wrapper-probe` (bin \"burin-wrapper-probe\")\n",
            "\n",
            "Caused by:\n",
            "  process didn't exit successfully: `rustc --crate-name burin_wrapper_probe` ",
            "(signal: 9, SIGKILL: kill)\n",
        );
        let WrapperProbe::Unmeasured { reason } = classify(false, stderr) else {
            panic!("a compile failure with no wrapper in it must stay unmeasured");
        };
        assert!(
            reason.contains("could not compile") && reason.contains("SIGKILL"),
            "the reason must carry cargo's error and how the process died, got {reason}"
        );
        assert!(
            !reason.starts_with("Compiling"),
            "the reason must not be cargo's progress line, got {reason}"
        );
    }

    /// Cargo failing to run rustc with NO wrapper in the command is not a
    /// wrapper finding. It is cargo or the toolchain being broken, and
    /// blaming the wrapper would block the run while naming the wrong thing.
    /// Found by this module's own positive controls: a harness that relocates
    /// `CARGO_HOME` takes rustc off the path, and every "a working wrapper
    /// must not block" case started failing with `rustc -vV` as the command.
    #[test]
    fn a_bare_rustc_failure_with_no_wrapper_is_unmeasured() {
        let stderr = "error: could not execute process `rustc -vV` (never executed)\n";
        let probe = classify(false, stderr);
        assert!(
            matches!(probe, WrapperProbe::Unmeasured { .. }),
            "a failure with no wrapper in the command must be unmeasured, got {probe:?}"
        );
    }

    /// The output-directory shape, captured from a real confined run: cargo
    /// names the path it could not open and puts the cause on the last line,
    /// and both are carried because the path alone does not say why.
    #[test]
    fn a_denied_output_directory_is_named_with_cargos_cause() {
        let stderr =
            "error: failed to open: /elsewhere/target/burin-preflight-Ab3/debug/.cargo-lock\n\
                      \n\
                      Caused by:\n\
                      \x20 Operation not permitted (os error 1)\n";
        let outcome = failed_output_directory(stderr, "/elsewhere/target/burin-preflight-Ab3")
            .expect("a failure naming the probe's output directory is an output-directory finding");
        assert!(
            outcome.contains(
                "failed to open: /elsewhere/target/burin-preflight-Ab3/debug/.cargo-lock"
            ),
            "the finding must quote the line naming the directory, got {outcome}"
        );
        assert!(
            outcome.contains("Operation not permitted"),
            "the finding must carry cargo's cause, got {outcome}"
        );
    }

    /// The arming case for the output-directory reader. A failure that says
    /// nothing about the probe's output directory is not an output-directory
    /// finding, and refusing a run over it would block the machine for
    /// something else entirely.
    #[test]
    fn a_failure_elsewhere_is_not_an_output_directory_finding() {
        let stderr = "error: could not execute process `/w rustc -vV` (never executed)\n";
        assert_eq!(
            failed_output_directory(stderr, "/elsewhere/target/burin-preflight-Ab3"),
            None,
            "only a failure naming the probe's own output directory is about the output tree"
        );
    }

    /// A command cargo QUOTES is not evidence about a directory.
    ///
    /// The linker's command line names the build output directory in several
    /// arguments, so a link failure matched the output-directory reader and
    /// was reported as the directory being unwritable. Captured from a real
    /// confined run on this Mac on 2026-09-21: the run was told to point
    /// `CARGO_TARGET_DIR` elsewhere, which would not have helped, because the
    /// compile had already succeeded and only the link failed (bc#9061).
    #[test]
    fn a_quoted_linker_command_naming_the_output_directory_is_not_a_directory_finding() {
        let stderr = concat!(
            "error: linking with `cc` failed: exit status: 1\n",
            "  = note: \"cc\" \"/p/target/burin-preflight-Ab3/debug/deps/symbols.o\" ",
            "\"-o\" \"/p/target/burin-preflight-Ab3/debug/deps/burin_wrapper_probe\"\n",
            "error: could not compile `burin-wrapper-probe` (lib) due to 1 previous error\n",
        );
        assert_eq!(
            failed_output_directory(stderr, "/p/target/burin-preflight-Ab3"),
            None,
            "a quoted command is not a filesystem finding, whatever paths it mentions"
        );
    }

    /// The positive control for the case above: a REAL failure naming the
    /// probe's output directory is still read as one, so the filter above
    /// narrows the reader rather than switching it off.
    #[test]
    fn a_real_write_failure_naming_the_output_directory_is_still_a_directory_finding() {
        let stderr = concat!(
            "error: failed to create directory `/p/target/burin-preflight-Ab3/debug`\n",
            "Caused by:\n",
            "  Operation not permitted (os error 1)\n",
        );
        let outcome = failed_output_directory(stderr, "/p/target/burin-preflight-Ab3")
            .expect("a write failure naming the directory is a directory finding");
        assert!(
            outcome.contains("burin-preflight-Ab3"),
            "the finding must name the directory, got {outcome}"
        );
    }

    /// Cargo's metadata is read for one field, and an answer without it is
    /// unmeasured rather than a directory guessed from the rules this module
    /// stopped re-implementing.
    #[test]
    fn the_output_directory_comes_out_of_cargos_metadata() {
        assert_eq!(
            output_directory_from_metadata(br#"{"target_directory":"/elsewhere/target"}"#)
                .expect("cargo named a target directory"),
            "/elsewhere/target"
        );
        assert!(
            output_directory_from_metadata(br#"{"packages":[]}"#).is_err(),
            "metadata with no target directory must not resolve to one"
        );
        assert!(
            output_directory_from_metadata(b"not json").is_err(),
            "an unreadable metadata answer must not resolve to a directory"
        );
    }
}
