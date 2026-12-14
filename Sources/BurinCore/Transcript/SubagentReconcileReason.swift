//
//  SubagentReconcileReason.swift
//  BurinCore
//

import Foundation

/// Canonical reason strings used when the reconcile pass at IDE restart
/// re-surfaces children persisted in the parent checkpoint. Centralized
/// so renderers (sidebar, tests, snapshot fixtures) stay in lockstep
/// instead of carrying separate literals that can drift apart.
public enum SubagentReconcileReason {
    public static let restoredFromCheckpoint = "Restored from checkpoint"
    public static let staleProcessRestart = "stale (process restart)"
    public static let discoveredRuntimeChild = "Discovered runtime child during restore"
}
