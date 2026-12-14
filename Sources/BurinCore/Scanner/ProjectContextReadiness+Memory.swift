//
//  ProjectContextReadiness+Memory.swift
//  BurinCore
//
//  The memories row of context readiness, built from one `knowledge/memory`
//  list read.
//

import Foundation

extension ProjectContextReadiness {
    /// nil means nobody loaded the list, which is not the same as an empty
    /// store. A listing that could not read a store says so instead of
    /// counting only what it did read as the whole picture.
    static func memoryComponent(memories listing: ProjectMemoryListing?) -> ProjectContextReadinessComponent {
        let kind = ContextArtifactKind.memory
        guard let listing else {
            return ProjectContextReadinessComponent(
                id: kind.componentId, title: kind.componentTitle, state: "not_checked",
                summary: "Not checked", count: 0, stale: false, gaps: [], artifacts: []
            )
        }
        let memories = listing.memories
        let inUse = memories.filter(\.steersAgent)
        let pending = memories.filter { $0.status == .pending }
        let stale = inUse.contains { $0.reviewFlag != nil }
        var gaps = pending.isEmpty ? [] : ["Review \(pending.count) pending memor\(pending.count == 1 ? "y" : "ies")."]
        let state: String
        if !listing.isComplete {
            state = "unavailable"
            gaps.insert(listing.unavailableReason ?? "Burin could not read every memory store.", at: 0)
        } else {
            state = inUse.isEmpty ? "empty" : stale ? "review_due" : "ready"
        }
        return ProjectContextReadinessComponent(
            id: kind.componentId,
            title: kind.componentTitle,
            state: state,
            summary: listing.isComplete
                ? "\(inUse.count) in use, \(pending.count) pending"
                : "Store unavailable; \(inUse.count) in use from what Burin could read",
            count: inUse.count,
            stale: stale,
            gaps: gaps,
            artifacts: inUse.prefix(8).map { memory in
                ProjectContextReadinessArtifact(
                    id: "memory:\(memory.id)",
                    kind: kind,
                    title: memory.text,
                    source: memory.source,
                    freshness: memory.reviewFlag == nil ? "ready" : "review_due",
                    relativePath: memory.scope == .project
                        ? ".harn/session-store.sqlite"
                        : "~/.burin/agent-context/.harn/session-store.sqlite",
                    detail: "scope=\(memory.scope.rawValue), status=\(memory.status.rawValue)"
                )
            }
        )
    }
}
