//! Host-side wiring for concurrent-agent coordination (bc#6497).
//!
//! Three responsibilities that all key on the same fact — who this run IS —
//! and so belong together rather than threaded through the responder:
//!
//! * publishing the run's ACP session id, the ONE stable identity the presence
//!   lease and the peer mailbox are keyed on;
//! * capturing the start-gate's decision so the run envelope can report it;
//! * keeping the claimed lease fresh for as long as the run lives.
//!
//! The policy itself lives in [`crate::presence_lease`] (pure, unit-testable)
//! and the refresher thread in [`crate::presence_keeper`]. This module is only
//! the seam between those and the host responder.

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde_json::Value;

use crate::presence_keeper::PresenceKeeper;
use crate::presence_lease;
use crate::{HostResponse, HostSessionControls, JSONRPC_INVALID_PARAMS};

/// The start-gate's decision, re-exported as the ONE owner of these spellings.
///
/// Consumers read a receipt's verdict through
/// [`PeerCoordinationVerdict::from_wire`] instead of comparing a string literal
/// of their own, so a renamed verdict breaks the build rather than silently
/// ceasing to match.
pub use presence_lease::Verdict as PeerCoordinationVerdict;

/// Release the presence lease `session_id` holds under `project_root`.
///
/// Exposed for the headless relocation path: when a `take_worktree` pivot ends
/// its turn, the claim has already re-homed that pass's lease into the
/// destination worktree. The pass is over, so the lease has to go — left in
/// place it stays live for the whole staleness window and the re-entered run
/// scans the worktree, finds its own predecessor overlapping, and pivots back
/// out of the tree it was just sent to.
pub fn release_presence_lease(project_root: &Path, session_id: &str) {
    let _ = presence_lease::release(
        project_root,
        &serde_json::json!({ "session_id": session_id }),
    );
}

impl HostSessionControls {
    /// Publish the run's ACP session id (from `session/new`).
    ///
    /// Harn must not derive this itself: `harness.agent.current_id()` answers
    /// with the run's session at the start-gate but with a freshly minted
    /// per-turn uuid inside the post-turn callback, so a lease claimed at the
    /// gate could never be found again from a turn boundary.
    pub fn set_agent_session_id(&self, value: Option<String>) {
        let normalized = value.and_then(|id| {
            let trimmed = id.trim().to_string();
            (!trimmed.is_empty()).then_some(trimmed)
        });
        *self
            .state
            .agent_session_id
            .lock()
            .expect("agent session id mutex poisoned") = normalized;
    }

    /// The run's ACP session id, if the driver has published one.
    pub fn agent_session_id(&self) -> Option<String> {
        self.state
            .agent_session_id
            .lock()
            .expect("agent session id mutex poisoned")
            .clone()
    }
}

/// The responder's coordination state: what the gate decided, and the thread
/// keeping this run's lease alive.
///
/// One field on the responder instead of two loose mutexes, so the lifecycle
/// (capture a decision, start a keeper, stop it on drop) has a single owner.
#[derive(Debug, Default)]
pub(crate) struct PeerCoordinationHost {
    /// Captured `runtime.set_peer_coordination` payload — the START-GATE
    /// decision (`{active, verdict, worktree_path, peer_count, elapsed_ms,
    /// session_id}`) the pipeline reached this run. Recorded for every verdict
    /// including `disabled`, so "the gate proceeded", "the gate was off", and
    /// "this pipeline never reached the gate" stay three distinguishable
    /// observations rather than one absent one.
    receipt: Mutex<Option<Value>>,
    /// Refreshes this run's lease for as long as the run lives. Started lazily
    /// by the first successful claim, so a run with the default-OFF
    /// coordination flag never spawns the thread. Dropped with the responder,
    /// which stops it.
    keeper: Mutex<Option<PresenceKeeper>>,
}

impl PeerCoordinationHost {
    /// The captured start-gate decision. Cloned rather than taken so the driver
    /// can read it without racing other post-turn reads. `None` means the
    /// pipeline never reached the gate, which is a DIFFERENT fact from the gate
    /// running and reporting `disabled`.
    pub(crate) fn receipt(&self) -> Option<Value> {
        self.receipt
            .lock()
            .expect("peer coordination mutex poisoned")
            .clone()
    }

    /// Record the decision the pipeline reports via
    /// `runtime.set_peer_coordination`.
    ///
    /// Captured verbatim as a JSON object; a non-object payload is rejected so
    /// a malformed report never masquerades as a real verdict.
    pub(crate) fn capture(&self, args: &Value) -> HostResponse {
        let Some(decision) = args.get("decision").filter(|value| value.is_object()) else {
            return HostResponse::Err {
                code: JSONRPC_INVALID_PARAMS,
                message: "runtime.set_peer_coordination requires object parameter `decision`"
                    .to_string(),
            };
        };
        *self
            .receipt
            .lock()
            .expect("peer coordination mutex poisoned") = Some(decision.clone());
        HostResponse::Ok(Value::Bool(true))
    }

    /// Start refreshing a lease the pipeline just claimed.
    ///
    /// The start-gate writes a lease once and the pipeline has no wall-clock
    /// timer, so without this the lease goes stale ~30s into the run and peers
    /// prune it. Keyed on the lease the host actually wrote, so the refresher
    /// and the claim can never disagree about which file to touch.
    ///
    /// A `take_worktree` claim re-homes the lease into the worktree, so the
    /// refresher follows it there rather than to the original checkout.
    pub(crate) fn keep_claimed_lease_fresh(
        &self,
        project_root: &Path,
        args: &Value,
        outcome: &Value,
    ) {
        if args.get("op").and_then(Value::as_str) != Some("claim") {
            return;
        }
        let Some(session_id) = outcome
            .get("lease_path")
            .and(args.get("session_id"))
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty())
        else {
            // No lease was written (an escalation, or a host that could not
            // isolate). Nothing to keep alive.
            return;
        };
        // The lease's home: the worktree on a pivot, else this checkout.
        let root = outcome
            .get("worktree_path")
            .and_then(Value::as_str)
            .filter(|path| !path.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| project_root.to_path_buf());

        let mut slot = self.keeper.lock().expect("presence keeper mutex poisoned");
        if slot.as_ref().is_some_and(|k| k.session_id() == session_id) {
            // Already refreshing this identity; a re-claim must not stack threads.
            return;
        }
        *slot = Some(PresenceKeeper::spawn(root, session_id.to_string()));
    }
}
