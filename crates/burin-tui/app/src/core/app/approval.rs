//! The session approval rung: which rule set a turn evaluates and who answers
//! its asks.

use burin_tui_permissions::permission_policy::{ApprovalMode, ApprovalResolver, ApprovalRung};

use super::App;

/// How many approvals a person answers by hand before the app tells them a
/// standing choice exists (bc#8752). Five is the founder's own count from the
/// session that filed the issue: enough that the asking is the experience, few
/// enough that the hint still arrives while it is useful.
const STANDING_APPROVAL_HINT_AFTER: u32 = 5;

impl App {
    /// The rule set this session evaluates: which calls resolve to allow, ask,
    /// or deny. Derived from the active rung so the two cannot drift.
    pub fn approval_mode(&self) -> ApprovalMode {
        self.approval_rung.mode
    }

    /// Switch the session approval rung and publish BOTH of its axes to the
    /// host session controls, so the next turn's projected `approval_policy`
    /// carries the matching mode overlay (bc#6486) and its loop installs the
    /// matching resolver (bc#8752).
    ///
    /// Publishing only the mode is the original defect: `auto-review` and
    /// `never` differ from their neighbours in the resolver alone, so a
    /// mode-only publish made choosing them a no-op that reported success.
    /// Route every change through here.
    pub fn set_approval_rung(&mut self, rung: ApprovalRung) {
        self.approval_rung = rung;
        self.host_session_controls.set_approval_mode(rung.mode);
        self.host_session_controls
            .set_approval_resolver(rung.resolver);
    }

    /// Count one approval the person answered by hand, and return the
    /// standing-choice hint at the moment they have answered enough of them.
    ///
    /// bc#8752: the rungs that stop the asking existed and were undiscoverable,
    /// so the only person who found them was one who already knew they were
    /// there. The hint is earned by repetition and shown once per session,
    /// because a hint that returns is the noise the same report complained
    /// about.
    ///
    /// Returns `None` once shown, and for a rung that does not ask anyway —
    /// under `never` or `auto-review` a person sees only what the reviewer
    /// declined, and there is no standing choice left to point them at.
    pub fn note_approval_answered(&mut self) -> Option<String> {
        self.approvals_answered = self.approvals_answered.saturating_add(1);
        if self.standing_approval_hint_shown
            || self.approvals_answered < STANDING_APPROVAL_HINT_AFTER
            || self.approval_rung.resolver != ApprovalResolver::Host
        {
            return None;
        }
        self.standing_approval_hint_shown = true;
        Some(format!(
            "You have answered {} approvals this session. \
             To stop being asked, pick a standing choice with /approve: \
             `auto-review` has a reviewer model answer them, `never` grants them all. \
             Either one is saved for new sessions.",
            self.approvals_answered
        ))
    }
}
