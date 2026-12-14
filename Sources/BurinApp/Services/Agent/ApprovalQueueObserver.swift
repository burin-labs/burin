//
//  ApprovalQueueObserver.swift
//  burin
//
//  MainActor bridge between `BurinCore.ApprovalQueue` (a Swift actor) and
//  the SwiftUI approval sheet. The actor owns truth; this observer
//  republishes its snapshot stream so views can drive bindings without
//  ever touching the actor from the main thread.
//

import BurinCore
import Combine
import Foundation

@MainActor
final class ApprovalQueueObserver: ObservableObject {
    @Published private(set) var pending: [ApprovalQueue.PendingApproval] = []

    let queue: ApprovalQueue
    private var subscriptionTask: Task<Void, Never>?

    init(queue: ApprovalQueue) {
        self.queue = queue
        self.subscriptionTask = Task { [weak self] in
            guard let stream = await self?.queue.subscribe() else { return }
            for await snapshot in stream {
                guard let self else { break }
                await MainActor.run { self.pending = snapshot }
            }
        }
    }

    deinit {
        subscriptionTask?.cancel()
    }

    func resolve(
        id: String,
        decision: AgentToolApprovalDecision,
        scope: ApprovalQueue.Scope
    ) {
        Task { [queue] in await queue.resolve(id: id, decision: decision, scope: scope) }
    }

    func bulkResolve(
        ids: [String],
        decision: AgentToolApprovalDecision,
        scope: ApprovalQueue.Scope
    ) {
        Task { [queue] in await queue.bulkResolve(ids: ids, decision: decision, scope: scope) }
    }

    func clearAll(reason: String) {
        Task { [queue] in await queue.clearAll(reason: reason) }
    }
}
