//
//  SubagentReconciler.swift
//  BurinApp
//
//  Pure reconciliation logic for the bridge reconnect path (#945).
//  Compares the runtime's live `__host_worker_list()` snapshot against
//  the checkpointed handles persisted on `SavedConversation` (#943) and
//  produces three buckets:
//
//  - `restored` — children present in both lists. UI re-renders them
//    with whatever the runtime status now says, since that's
//    authoritative.
//  - `stale` — children only in the checkpoint. The runtime didn't
//    restore them on its end; UI shows a "stale (process restart)"
//    badge with a `Forget` affordance.
//  - `discovered` — children only in the runtime. The IDE didn't
//    record them at checkpoint time (e.g. spawned cloud-side after
//    the parent persisted). UI shows them with a "discovered" badge.
//
//  This module is intentionally pure — no bridge wiring, no UI, no
//  cloud calls. The downstream caller drives those side effects after
//  inspecting the `SubagentReconciliation` value. That makes the
//  reconcile logic trivially testable and easy to compose with cloud
//  fallback (best-effort: when the cloud query fails, the caller
//  drops `cloudOnly` and uses the local-only reconciliation here).
//

import BurinCore
import Foundation

/// Outcome of one reconcile pass. Holds three disjoint lists of
/// children categorized by where the IDE knew about them at reconnect
/// time.
struct SubagentReconciliation: Equatable, Sendable {
    /// Children present in both the checkpoint and the runtime. The
    /// `runtime` element is the post-restore status (authoritative);
    /// `checkpointed` is the snapshot the IDE persisted at checkpoint
    /// time and is kept so the UI can render "was X, now Y" deltas if
    /// it wants.
    struct Restored: Equatable, Sendable {
        let checkpointed: SubagentHandle
        let runtime: SubagentHandle
    }

    var restored: [Restored]
    var stale: [SubagentHandle]
    var discovered: [SubagentHandle]

    init(
        restored: [Restored] = [],
        stale: [SubagentHandle] = [],
        discovered: [SubagentHandle] = []
    ) {
        self.restored = restored
        self.stale = stale
        self.discovered = discovered
    }

    /// Total number of children the IDE will display after this
    /// reconcile pass — every bucket is rendered, just with different
    /// chrome.
    var totalCount: Int {
        restored.count + stale.count + discovered.count
    }

    var isEmpty: Bool { totalCount == 0 }
}

/// Stateless function-style reconciler. The two inputs are deliberately
/// `[SubagentHandle]` rather than richer registry types so the same
/// logic can serve the local-only reconcile (no cloud reachable) and
/// the cloud-augmented reconcile (cloud's `suspended` set merged into
/// `checkpointed`). The caller controls which set is which.
enum SubagentReconciler {
    /// Categorize `runtime` vs `checkpointed` into restored / stale /
    /// discovered. Matching is by `handle` (the per-process stable id);
    /// duplicate handles within either input are tolerated and treated
    /// as last-write-wins (deterministic iteration order).
    static func reconcile(
        checkpointed: [SubagentHandle],
        runtime: [SubagentHandle]
    ) -> SubagentReconciliation {
        // Index both sides by handle for O(n+m) categorization.
        var checkpointIndex: [String: SubagentHandle] = [:]
        for handle in checkpointed {
            checkpointIndex[handle.handle] = handle
        }
        var runtimeIndex: [String: SubagentHandle] = [:]
        for handle in runtime {
            runtimeIndex[handle.handle] = handle
        }

        var restored: [SubagentReconciliation.Restored] = []
        var stale: [SubagentHandle] = []
        var discovered: [SubagentHandle] = []

        // Walk the checkpoint first so the restored / stale outputs
        // keep the persisted order — UI lists generally want the user
        // to see their last-saved children at their original positions.
        // Dedupe by handle so duplicate inputs don't fan out into the
        // output buckets; the canonical entry per handle comes from
        // `checkpointIndex`, which holds the last-write-wins value.
        var seenCheckpointHandles: Set<String> = []
        for checkpoint in checkpointed where seenCheckpointHandles.insert(checkpoint.handle).inserted {
            let canonical = checkpointIndex[checkpoint.handle] ?? checkpoint
            if let runtimeMatch = runtimeIndex[canonical.handle] {
                restored.append(
                    SubagentReconciliation.Restored(
                        checkpointed: canonical,
                        runtime: runtimeMatch
                    )
                )
            } else {
                stale.append(canonical)
            }
        }
        // Discovered = runtime entries we never persisted. Same dedupe:
        // duplicate runtime handles collapse to a single entry, the
        // last-write-wins record being authoritative.
        var seenRuntimeHandles: Set<String> = []
        for runtimeHandle in runtime
            where checkpointIndex[runtimeHandle.handle] == nil
                && seenRuntimeHandles.insert(runtimeHandle.handle).inserted {
            let canonical = runtimeIndex[runtimeHandle.handle] ?? runtimeHandle
            discovered.append(canonical)
        }
        return SubagentReconciliation(restored: restored, stale: stale, discovered: discovered)
    }
}
