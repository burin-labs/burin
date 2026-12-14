//! How the build preflight's measurements are written down, as
//! `burin.build_preflight.v1`.
//!
//! Split from `run_authority` because it is a different job: that module
//! decides whether a run may start, this one records what was measured. The
//! receipt is hand-built rather than derived, so the enum and its wire string
//! stay visibly beside each other (bc#9079).

use super::compiler_wrapper::{BuildPreflight, CompilerCache, OutputDirectoryProbe, WrapperProbe};
use super::link_probe::{LinkNotRequiredReason, LinkProbe};

/// The directory the link probe should build into: the one this preflight
/// actually measured as writable, and nothing otherwise.
///
/// Pointing the probe at a directory the preflight found unwritable would
/// fail it for a reason that is already reported, and report that failure a
/// second time as a link refusal.
pub(crate) fn measured_output_directory(preflight: &BuildPreflight) -> Option<&std::path::Path> {
    match &preflight.output_directory {
        OutputDirectoryProbe::Writable { directory } => Some(std::path::Path::new(directory)),
        _ => None,
    }
}

/// What the build preflight measured for this run, as
/// `burin.build_preflight.v1`.
///
/// Session evidence, and the half of bc#8865 that is not a refusal. An
/// `Unmeasured` probe declares nothing on purpose — the probe genuinely
/// learned nothing, and inventing a refusal from that would block runs over
/// an unrelated failure — but the reason used to be dropped at the call site,
/// so a host where this preflight can never fire looked identical to a host
/// where it fired and found nothing wrong. Measured on a Blacksmith Linux
/// runner, which has seccomp and no Landlock: the profile the product
/// resolves requires Landlock, the process-sandbox seam refuses to build the
/// child at all, and every run there silently skipped both checks.
///
/// Reported for every run, including the clean one, because an absent report
/// is a report nobody wrote rather than a preflight with nothing to say.
pub(crate) fn build_preflight_report(
    preflight: &BuildPreflight,
    compiler_probe_elapsed: std::time::Duration,
) -> serde_json::Value {
    let wrapper = match &preflight.wrapper {
        WrapperProbe::Ready => serde_json::json!({"state": "ready"}),
        WrapperProbe::Unusable { command, outcome } => serde_json::json!({
            "state": "unusable",
            "command": command,
            "outcome": outcome,
        }),
        WrapperProbe::NeedsLoopback { command, outcome } => serde_json::json!({
            "state": "needs_loopback",
            "command": command,
            "outcome": outcome,
        }),
        WrapperProbe::Unmeasured { reason } => serde_json::json!({
            "state": "unmeasured",
            "reason": reason,
        }),
    };
    // The refused shape is absent by construction: a run whose output
    // directory cannot be written never reaches a report, because
    // preparation returns the refusal instead.
    let output_directory = match &preflight.output_directory {
        OutputDirectoryProbe::Writable { directory } => serde_json::json!({
            "state": "writable",
            "directory": directory,
        }),
        OutputDirectoryProbe::Unwritable { directory, outcome } => serde_json::json!({
            "state": "unwritable",
            "directory": directory,
            "outcome": outcome,
        }),
        OutputDirectoryProbe::Unmeasured { reason } => serde_json::json!({
            "state": "unmeasured",
            "reason": reason,
        }),
    };
    // Configuration left unchanged doesn't imply that the probe succeeded or
    // that a later command used the wrapper or hit a compiler cache.
    let compiler_cache = match &preflight.compiler_cache {
        CompilerCache::NotRequired => serde_json::json!({"state": "not_required"}),
        CompilerCache::ConfigurationPreserved => {
            serde_json::json!({"state": "configuration_preserved"})
        }
        CompilerCache::Neutralised { first_outcome } => serde_json::json!({
            "state": "neutralised",
            "configured_wrapper_outcome": first_outcome,
        }),
        CompilerCache::Refused {
            first_outcome,
            neutralised_outcome,
        } => serde_json::json!({
            "state": "refused",
            "configured_wrapper_outcome": first_outcome,
            "neutralised_outcome": neutralised_outcome,
        }),
    };
    // The link verdict states what was measured, including that nothing was.
    // `not_required` is not a pass: a reader has to be able to tell a run that
    // linked from one that was never asked to (#9079).
    let link = match &preflight.link {
        LinkProbe::Unavailable { linker, outcome } => serde_json::json!({
            "state": preflight.link.state(),
            "linker": linker,
            "outcome": outcome,
        }),
        LinkProbe::Unmeasured { reason } => serde_json::json!({
            "state": preflight.link.state(),
            "reason": reason,
        }),
        // The reason is carried because "nobody asked" has four causes and one
        // of them, an unrecognised verifier, is a real coverage gap. Folding
        // them together would hide it inside a state that reads like a
        // decision (#9079).
        LinkProbe::NotRequired { reason } => serde_json::json!({
            "state": preflight.link.state(),
            "reason": reason.as_str(),
            "verifier": match reason {
                LinkNotRequiredReason::VerifierUnrecognised { verifier } => {
                    serde_json::Value::String(verifier.clone())
                }
                _ => serde_json::Value::Null,
            },
        }),
        LinkProbe::Ready => serde_json::json!({
            "state": preflight.link.state(),
        }),
    };
    serde_json::json!({
        "schema": "burin.build_preflight.v1",
        "compiler_probe_ms": compiler_probe_elapsed.as_millis().min(u128::from(u64::MAX)) as u64,
        "compiler_wrapper": wrapper,
        "output_directory": output_directory,
        "compiler_cache": compiler_cache,
        "compiler_cache_line": preflight.compiler_cache.receipt_line(),
        "link": link,
    })
}
