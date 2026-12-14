//! How a headless run answers Harn's command-policy consent requests: the
//! `--command-policy` strictness and the run authority it is read against.

use anyhow::{anyhow, Result};
use burin_tui_host::{CommandConsentPolicy, EscapingLabelPolicy};

/// Resolve `--command-policy` into the typed gate behavior.
///
/// One resolver so the steering list and the consent envelope cannot end up on
/// different strictness settings; the value is also what reaches the Harn side
/// as pipeline input.
pub(crate) fn escaping_label_policy_for(requested: Option<&str>) -> Result<EscapingLabelPolicy> {
    let Some(raw) = requested.map(str::trim).filter(|value| !value.is_empty()) else {
        return Ok(EscapingLabelPolicy::default());
    };
    EscapingLabelPolicy::parse(raw)
        .ok_or_else(|| anyhow!("--command-policy must be `steer` or `strict`"))
}

/// How this run answers a Harn command-policy consent request.
///
/// Derived from run authority, not from the permission policy. `approval_available`
/// is the operator saying yes to this run's envelope up front (`--approve auto`,
/// which is the eval lane's own argv). Once they have, a deterministic risk label
/// is not a reason to refuse work inside that envelope -- and the labels that
/// escape it are refused by the envelope itself, by name.
pub(crate) fn command_consent_for(
    approval_available: bool,
    escaping: EscapingLabelPolicy,
) -> CommandConsentPolicy {
    if approval_available {
        // Headless and eval runs default to recording an escape rather than
        // refusing it: there is no approval UI here, so a refusal had no route
        // to yes. `EscapingLabelPolicy::Refuse` restores the strict behavior.
        CommandConsentPolicy::AuthorizedWorkspace(escaping)
    } else {
        CommandConsentPolicy::FollowPermissionPolicy
    }
}
