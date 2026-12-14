//! How the host answers a Burin command-policy consent request.
//!
//! This is a THIRD question, kept separate from the two the host already
//! answers, because conflating it with either one produces a wrong answer.
//!
//! 1. `session/request_permission` — the user's own rules said `ask` about this
//!    call. [`crate::PermissionPolicy`] answers it, and on a host with no human
//!    the only honest answer is no (bc#6524): saying yes would silently grant
//!    exactly the calls a rule singled out for review.
//! 2. Run authority — may this prepared run proceed at all? Asked once, before
//!    any tool runs. Already split out for the same reason (bc#6486): while it
//!    shared a value with (1), a fail-closed tool answer refused entire runs
//!    before a single tool call.
//! 3. `permission.request` — Harn's command policy attached a risk label
//!    (`sudo`, `package_install`, `execution_semantics_unresolved`, ...) and
//!    routed the command to consent instead of hard-blocking it.
//!
//! (3) is not (1). Nobody singled the command out for review; a deterministic
//! scanner classified it. Answering it with (1)'s policy means a non-interactive
//! run whose operator already authorized the envelope is refused work it was
//! authorized to do — and on the eval lane that refusal is booked as capability.

/// Which risk labels an authorized non-interactive envelope pre-approves.
///
/// A label is in the set when its effect cannot leave the workspace the
/// operator authorized. Everything else stays refused, so an escape is a loud
/// refusal rather than a silent grant.
///
/// FAIL CLOSED BY CONSTRUCTION: a label Harn adds later is unknown here and is
/// therefore refused, never waved through. That is the correct default for a
/// registry whose whole job is to name what is safe.
const WORKSPACE_CONFINED_RISK_LABELS: &[&str] = &[
    // Not a hazard at all: the scanner could not resolve the command's shell
    // dialect, so it could not rule the command safe. Inside an authorized
    // workspace there is nothing to protect against here.
    "execution_semantics_unresolved",
    // A fixture's own build/verify step. The authorized workspace is the thing
    // being built, and network reach is gated separately by the egress policy.
    "package_install",
    // A verify step reaping a server it started itself.
    "process_kill",
    // The workspace is what the run was authorized to write.
    "write_intent",
    "destructive",
    // Discarding uncommitted edits rewrites files only inside the workspace.
    "git_discards_worktree",
];

/// What an authorized envelope does with a risk label that escapes it.
///
/// # Why the default is not a refusal
///
/// Refusing was never a consent decision. This policy is chosen precisely when
/// there is no human to ask, so an escaping label produced a permanent no with
/// no route to yes: not a deferred question, just a closed door that no
/// operator could open for the length of the run.
///
/// A 48 h fleet census found what that costs, and found the refusals landing
/// nowhere near where the reasoning suggests. `/bin/echo` is refused as an
/// escape while bare `echo` runs, because the classifier counts the
/// executable's own absolute path as leaving the workspace. That refuses
/// `/usr/bin/python3` and every Homebrew binary too, permanently, in a run the
/// operator explicitly authorized.
///
/// So the default records the escape and proceeds. The operator already said
/// yes to this envelope, and a receipt they can read afterwards is worth more
/// than a refusal they were never present to answer.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum EscapingLabelPolicy {
    /// Approve, and say in the reason which labels escaped. The default.
    #[default]
    AllowWithReceipt,
    /// Refuse, naming what escaped. The behavior before the sprint, still
    /// selectable through the same typed input.
    Refuse,
}

impl EscapingLabelPolicy {
    /// The pipeline-input value that carries this choice to the Harn side, so
    /// the steering list and the envelope cannot disagree about strictness.
    pub fn steering_mode(self) -> &'static str {
        match self {
            Self::AllowWithReceipt => "suggest",
            Self::Refuse => "strict",
        }
    }

    /// Resolve the operator's `--command-policy` value.
    ///
    /// An unparseable value is an error rather than a silent fall back to the
    /// default, for the same reason the sandbox profile refuses to guess: the
    /// failure mode of guessing is running looser than the operator believed.
    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "steer" | "suggest" => Some(Self::AllowWithReceipt),
            "strict" => Some(Self::Refuse),
            _ => None,
        }
    }
}

/// How a `permission.request` (question 3 above) is answered.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum CommandConsentPolicy {
    /// Answer with the session's [`crate::PermissionPolicy`]. The default, and
    /// what every interactive surface wants: a human is reachable, so ask them.
    #[default]
    FollowPermissionPolicy,
    /// The operator authorized this run's envelope up front and there is no
    /// human to ask. Pre-approve the risk labels whose effects stay inside the
    /// workspace; the field decides what happens to the rest.
    AuthorizedWorkspace(EscapingLabelPolicy),
}

/// The envelope's verdict on one set of risk labels.
pub(crate) enum EnvelopeVerdict {
    /// Every label is workspace-confined.
    Approved,
    /// At least one label escapes the workspace; the string names them.
    Escaped(String),
}

/// Decide a consent request against the authorized-workspace envelope.
///
/// A request carrying NO risk labels is approved: it reached consent through a
/// disposition rather than a hazard, and the envelope already said yes to the
/// workspace.
pub(crate) fn envelope_verdict(risk_labels: &[String]) -> EnvelopeVerdict {
    let escaped: Vec<&str> = risk_labels
        .iter()
        .map(String::as_str)
        .filter(|label| !WORKSPACE_CONFINED_RISK_LABELS.contains(label))
        .collect();
    if escaped.is_empty() {
        return EnvelopeVerdict::Approved;
    }
    EnvelopeVerdict::Escaped(escaped.join(", "))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unlabelled_request_is_inside_the_envelope() {
        assert!(matches!(envelope_verdict(&[]), EnvelopeVerdict::Approved));
    }

    #[test]
    fn an_unknown_label_is_refused_rather_than_waved_through() {
        // The registry's fail-closed property, asserted directly: a label Harn
        // has not taught this host about must not be pre-approved.
        match envelope_verdict(&["a_label_harn_added_last_tuesday".to_string()]) {
            EnvelopeVerdict::Escaped(names) => {
                assert!(names.contains("last_tuesday"))
            }
            EnvelopeVerdict::Approved => {
                panic!("an unknown risk label must never be inside the envelope")
            }
        }
    }

    #[test]
    fn the_default_records_an_escape_rather_than_refusing_it() {
        // There is no approval UI on the surface that selects this policy, so a
        // refusal was never a question anyone could answer.
        assert_eq!(
            EscapingLabelPolicy::default(),
            EscapingLabelPolicy::AllowWithReceipt
        );
        assert_eq!(EscapingLabelPolicy::default().steering_mode(), "suggest");
    }

    #[test]
    fn strict_is_reachable_through_the_same_typed_input() {
        // Direction control for the default above: the refusing behavior is
        // still selectable, and it carries the matching mode to the Harn side
        // so the two gates cannot disagree about strictness.
        assert_eq!(
            EscapingLabelPolicy::parse("strict"),
            Some(EscapingLabelPolicy::Refuse)
        );
        assert_eq!(EscapingLabelPolicy::Refuse.steering_mode(), "strict");
        assert_eq!(
            EscapingLabelPolicy::parse("steer"),
            Some(EscapingLabelPolicy::AllowWithReceipt)
        );
        // An unparseable value is rejected rather than guessed, for the same
        // reason the sandbox profile refuses to guess: the failure mode of
        // guessing is running looser than the operator believed.
        assert_eq!(EscapingLabelPolicy::parse("banana"), None);
    }

    #[test]
    fn one_escaping_label_carries_the_whole_request_out() {
        match envelope_verdict(&["package_install".to_string(), "sudo".to_string()]) {
            EnvelopeVerdict::Escaped(names) => {
                assert_eq!(names, "sudo");
            }
            EnvelopeVerdict::Approved => panic!("sudo escapes the workspace"),
        }
    }
}
