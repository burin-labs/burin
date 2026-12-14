//
//  SubagentCheckpointBuilder.swift
//  BurinApp
//

import BurinCore
import Foundation

enum SubagentCheckpointBuilder {
    static func checkpointChildren(
        trace: PipelineTrace?,
        transcriptStore: TranscriptStore,
        existing: [SubagentHandle]? = nil
    ) -> [SubagentHandle]? {
        let closedRuntimeHandles = Set(latestWorkerUpdates(in: trace).compactMap { update -> String? in
            let status = SubagentHandleStatus(rawValue: update.status)
            return status.isClosed ? update.workerId.trimmedNonEmpty : nil
        })
        let handles = mergedHandles([
            existing ?? [],
            handlesFromTranscriptStore(transcriptStore),
            runtimeHandles(trace: trace)
        ])
        let active = handles.filter { handle in
            !closedRuntimeHandles.contains(handle.handle) && !handle.status.isClosed
        }
        return active.isEmpty ? nil : active
    }

    static func runtimeHandles(trace: PipelineTrace?) -> [SubagentHandle] {
        handlesFromWorkerUpdates(latestWorkerUpdates(in: trace)).filter { !$0.status.isClosed }
    }

    private static func latestWorkerUpdates(in trace: PipelineTrace?) -> [PipelineTrace.WorkerUpdate] {
        guard let trace else { return [] }
        var order: [String] = []
        var latestByWorkerID: [String: PipelineTrace.WorkerUpdate] = [:]
        for update in trace.workerUpdates {
            guard let workerID = update.workerId.trimmedNonEmpty else { continue }
            if latestByWorkerID[workerID] == nil {
                order.append(workerID)
            }
            latestByWorkerID[workerID] = update
        }
        return order.compactMap { latestByWorkerID[$0] }
    }

    private static func handlesFromWorkerUpdates(
        _ updates: [PipelineTrace.WorkerUpdate]
    ) -> [SubagentHandle] {
        updates.compactMap { update in
            guard let handle = update.workerId.trimmedNonEmpty else { return nil }
            let status = SubagentHandleStatus(rawValue: update.status)
            return SubagentHandle(
                handle: handle,
                childSessionId: firstString(
                    in: update.metadata,
                    keys: ["child_session_id", "childSessionId", "session_id", "sessionId"]
                ),
                status: status,
                summary: summary(
                    workerName: update.workerName,
                    detail: firstString(in: update.metadata, keys: ["task", "summary"])
                )
            )
        }
    }

    private static func handlesFromTranscriptStore(_ store: TranscriptStore) -> [SubagentHandle] {
        store.entries.compactMap { entry in
            guard case .subagentSuspension(let suspension) = entry else { return nil }
            guard suspension.state.shouldPersistInSubagentCheckpoint else { return nil }
            let status = SubagentHandleStatus(rawValue: suspension.status ?? suspension.state.checkpointStatus)
            guard !status.isClosed else { return nil }
            return SubagentHandle(
                handle: suspension.handle,
                childSessionId: suspension.sessionId,
                status: status,
                summary: summary(workerName: suspension.workerName, detail: suspension.reason)
            )
        }
    }

    private static func mergedHandles(_ sources: [[SubagentHandle]]) -> [SubagentHandle] {
        var order: [String] = []
        var byHandle: [String: SubagentHandle] = [:]
        for handle in sources.flatMap({ $0 }) {
            guard handle.handle.trimmedNonEmpty != nil else { continue }
            if byHandle[handle.handle] == nil {
                order.append(handle.handle)
            }
            byHandle[handle.handle] = mergedHandle(
                existing: byHandle[handle.handle],
                incoming: handle
            )
        }
        return order.compactMap { byHandle[$0] }
    }

    private static func mergedHandle(
        existing: SubagentHandle?,
        incoming: SubagentHandle
    ) -> SubagentHandle {
        guard let existing else { return incoming }
        var merged = incoming
        if merged.childSessionId == nil {
            merged.childSessionId = existing.childSessionId
        }
        if merged.summary.trimmedNonEmpty == nil {
            merged.summary = existing.summary
        }
        return merged
    }

    private static func summary(workerName: String?, detail: String?) -> String {
        let name = workerName.trimmedNonEmpty ?? "Subagent"
        guard let detail = detail.trimmedNonEmpty,
              detail.caseInsensitiveCompare(name) != .orderedSame else {
            return name
        }
        return "\(name): \(detail)"
    }

    private static func firstString(in metadata: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = metadata[key] as? String,
               let trimmed = value.trimmedNonEmpty {
                return trimmed
            }
        }
        return nil
    }
}

private extension SubagentSuspensionEntry.State {
    var shouldPersistInSubagentCheckpoint: Bool {
        switch self {
        case .suspended, .parked, .stale, .discovered:
            return true
        case .resumed, .cancelled:
            return false
        }
    }

    var checkpointStatus: String {
        switch self {
        case .suspended, .parked, .discovered:
            return "suspended"
        case .stale:
            return "stale"
        case .resumed:
            return "completed"
        case .cancelled:
            return "cancelled"
        }
    }
}
