//
//  SubagentRestoreRenderer.swift
//  BurinApp
//

import BurinCore
import Foundation

extension ConversationManager {
    func restoreCheckpointedSubagents(_ checkpointed: [SubagentHandle]?) {
        let checkpointed = checkpointed ?? []
        let runtime = SubagentCheckpointBuilder.runtimeHandles(trace: runtimeState.pipelineTrace)
        let reconciliation = SubagentReconciler.reconcile(
            checkpointed: checkpointed,
            runtime: runtime
        )
        guard !reconciliation.isEmpty else { return }

        for restored in reconciliation.restored {
            upsertRestoredSubagent(restored.runtime, fallback: restored.checkpointed)
        }
        for stale in reconciliation.stale {
            upsertStaleSubagent(stale)
        }
        for discovered in reconciliation.discovered {
            upsertDiscoveredSubagent(discovered)
        }
    }

    private func upsertRestoredSubagent(_ handle: SubagentHandle, fallback: SubagentHandle) {
        transcriptStore.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: handle.handle,
            sessionId: handle.childSessionId ?? fallback.childSessionId,
            workerName: displayName(for: handle),
            reason: SubagentReconcileReason.restoredFromCheckpoint,
            status: handle.status.rawValue,
            state: .suspended
        )))
    }

    private func upsertStaleSubagent(_ handle: SubagentHandle) {
        transcriptStore.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: handle.handle,
            sessionId: handle.childSessionId,
            workerName: displayName(for: handle),
            reason: SubagentReconcileReason.staleProcessRestart,
            status: "stale",
            state: .stale
        )))
    }

    private func upsertDiscoveredSubagent(_ handle: SubagentHandle) {
        transcriptStore.apply(.upsertSubagentSuspension(SubagentSuspensionEntry(
            handle: handle.handle,
            sessionId: handle.childSessionId,
            workerName: displayName(for: handle),
            reason: SubagentReconcileReason.discoveredRuntimeChild,
            status: handle.status.rawValue,
            state: .discovered
        )))
    }

    private func displayName(for handle: SubagentHandle) -> String {
        let summary = handle.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return String(localized: "Subagent") }
        if let colon = summary.firstIndex(of: ":") {
            let prefix = summary[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            return prefix.isEmpty ? String(localized: "Subagent") : String(prefix)
        }
        return summary
    }
}
