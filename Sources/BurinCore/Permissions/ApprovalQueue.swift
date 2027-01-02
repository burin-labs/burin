//
//  ApprovalQueue.swift
//  BurinCore
//
//  Cross-surface approval queue. Surfaces (IDE, TUI, any future ACP
//  consumer) enqueue `PermissionApprovalRequest`s and await a decision;
//  the queue persists "always" decisions through `PermissionPolicyStore`
//  and caches "session" decisions in-actor.
//
//  Replaces the prior text-input prompt embedded in `IDEAgentDelegate`
//  and gives every approval surface the same vocabulary (queue depth,
//  scope choice, bulk actions, persistent rule writes).
//

import Foundation

public actor ApprovalQueue {
    public struct PendingApproval: Sendable, Identifiable, Equatable {
        public let id: String
        public let request: PermissionApprovalRequest
        public let createdAt: Date

        public init(id: String, request: PermissionApprovalRequest, createdAt: Date) {
            self.id = id
            self.request = request
            self.createdAt = createdAt
        }
    }

    /// How long to remember a decision. `.oneShot` is the default — it
    /// only resolves the in-flight request. `.session` caches the decision
    /// in-actor for the queue's lifetime. `.alwaysWorkspace` / `.alwaysUser`
    /// persist a rule through `PermissionPolicyStore`.
    public enum Scope: String, Sendable, Equatable, CaseIterable {
        case oneShot
        case session
        case alwaysWorkspace
        case alwaysUser
    }

    public struct Resolution: Sendable, Equatable {
        public let id: String
        public let decision: AgentToolApprovalDecision
        public let scope: Scope

        public init(id: String, decision: AgentToolApprovalDecision, scope: Scope) {
            self.id = id
            self.decision = decision
            self.scope = scope
        }
    }

    private struct CardApproval {
        let toolCallId: String
        let toolName: String
        let command: String
    }

    private var pending: [PendingApproval] = []
    private var resolvers: [String: CheckedContinuation<AgentToolApprovalDecision, Never>] = [:]
    private var preResolved: [String: AgentToolApprovalDecision] = [:]
    private var sessionRules: [String: PermissionPolicyRule] = [:]
    /// One entry per call, so two identical calls approved together each answer their gate.
    private var cardApprovals: [CardApproval] = []
    private var observers: [UUID: AsyncStream<[PendingApproval]>.Continuation] = [:]
    private var policyStore: PermissionPolicyStore?
    private let now: @Sendable () -> Date

    public init(
        policyStore: PermissionPolicyStore? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.policyStore = policyStore
        self.now = now
    }

    /// Update the policy store backing "always" decisions. Called by the
    /// conversation manager whenever the project root changes (the store
    /// is cheap to rebuild and binds the workspace path).
    public func setPolicyStore(_ store: PermissionPolicyStore?) {
        self.policyStore = store
    }

    // MARK: - Enqueue

    /// Add a request to the queue. If the same `(toolName, action)` is
    /// already cached as a session decision, this resolves the request
    /// inline without UI surfacing. Returns the assigned queue id, used
    /// by tests and by `decision(for:)`.
    @discardableResult
    public func enqueue(
        _ request: PermissionApprovalRequest,
        id explicitID: String? = nil,
        createdAt: Date? = nil
    ) -> String {
        let id = explicitID ?? request.id ?? UUID().uuidString
        // A remembered per-call answer is not a decision about the folder.
        if !request.isWorkspaceTrustAsk,
           let cached = policyStore?.sessionDecision(for: request, rules: Array(sessionRules.values)) {
            preResolved[id] = cached
            return id
        }
        let pendingItem = PendingApproval(
            id: id,
            request: request,
            createdAt: createdAt ?? now()
        )
        pending.append(pendingItem)
        pending.sort(by: ApprovalQueue.ordered(_:before:))
        broadcast()
        return id
    }

    /// Wait for a decision on a previously enqueued request. If the
    /// request was resolved before this call (e.g. session cache hit on
    /// enqueue), returns the cached decision immediately.
    public func decision(for id: String) async -> AgentToolApprovalDecision {
        if let cached = preResolved.removeValue(forKey: id) {
            return cached
        }
        return await withCheckedContinuation { continuation in
            resolvers[id] = continuation
        }
    }

    /// Convenience: enqueue + await. The canonical entrypoint for host
    /// code that just wants a decision back.
    public func request(_ request: PermissionApprovalRequest) async -> AgentToolApprovalDecision {
        let id = enqueue(request)
        return await decision(for: id)
    }

    // MARK: - Snapshot / subscribe

    public func snapshot() -> [PendingApproval] { pending }

    /// Subscribe to queue depth changes. The stream yields the current
    /// snapshot immediately, then each time the queue changes. Cancelling
    /// the iterating Task tears down the subscription automatically.
    public func subscribe() -> AsyncStream<[PendingApproval]> {
        let observerID = UUID()
        let (stream, continuation) = AsyncStream<[PendingApproval]>.makeStream()
        observers[observerID] = continuation
        continuation.yield(pending)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(observerID) }
        }
        return stream
    }

    // MARK: - Resolve

    public func resolve(
        id: String,
        decision: AgentToolApprovalDecision,
        scope: Scope = .oneShot
    ) {
        bulkResolve(ids: [id], decision: decision, scope: scope)
    }

    public func bulkResolve(
        ids: [String],
        decision: AgentToolApprovalDecision,
        scope: Scope = .oneShot
    ) {
        let idSet = Set(ids)
        let resolved = pending.filter { idSet.contains($0.id) }
        pending.removeAll { idSet.contains($0.id) }
        broadcast()
        for item in resolved {
            apply(scope: item.request.needsThePerson ? .oneShot : scope, request: item.request, decision: decision)
            // Only a tool call's own card: the command gate carries no call id.
            if decision.approved, let toolCallId = item.request.toolCallId,
               let command = item.request.rawArguments["command"]?.stringValue {
                cardApprovals.append(CardApproval(
                    toolCallId: toolCallId,
                    toolName: item.request.toolName,
                    command: command.trimmingCharacters(in: .whitespacesAndNewlines)
                ))
            }
            if let continuation = resolvers.removeValue(forKey: item.id) {
                continuation.resume(returning: decision)
            } else {
                preResolved[item.id] = decision
            }
        }
    }

    /// Resolve every pending request with the same denial decision. Used
    /// when a surface tears down (conversation closed, agent cancelled).
    public func clearAll(reason: String) {
        let items = pending
        pending.removeAll()
        cardApprovals.removeAll()
        broadcast()
        let cancelled = AgentToolApprovalDecision(approved: false, reason: reason)
        for item in items {
            if let continuation = resolvers.removeValue(forKey: item.id) {
                continuation.resume(returning: cancelled)
            } else {
                preResolved[item.id] = cancelled
            }
        }
    }

    // MARK: - Session cache controls

    public func sessionCachedAction(for request: PermissionApprovalRequest) -> PermissionPolicyAction? {
        guard let decision = policyStore?.sessionDecision(for: request, rules: Array(sessionRules.values)) else { return nil }
        return decision.approved ? .allow : .deny
    }

    public func clearSessionCache() {
        sessionRules.removeAll()
        cardApprovals.removeAll()
    }

    /// One decision, one card: a person's yes on this tool and exact command's
    /// card answers the command gate that same call reaches next, once.
    public func consumeCardApproval(tool: String, command: String) -> Bool {
        guard let index = cardApprovals.firstIndex(where: {
            $0.toolName == tool && $0.command == command
        }) else { return false }
        cardApprovals.remove(at: index)
        return true
    }

    /// A call that ended without reaching its gate leaves no yes behind.
    public func releaseCardApproval(toolCallId: String) {
        cardApprovals.removeAll { $0.toolCallId == toolCallId }
    }

    /// A finished turn leaves no yes behind.
    public func releaseAllCardApprovals() {
        cardApprovals.removeAll()
    }

    // MARK: - Private

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func broadcast() {
        let snapshot = pending
        for continuation in observers.values {
            continuation.yield(snapshot)
        }
    }

    private func apply(
        scope: Scope,
        request: PermissionApprovalRequest,
        decision: AgentToolApprovalDecision
    ) {
        let action: PermissionPolicyAction = decision.approved ? .allow : .deny
        switch scope {
        case .oneShot:
            break
        case .session:
            if let rule = try? policyStore?.captureRule(request: request, action: action) {
                sessionRules[rule.id] = rule
            }
        case .alwaysWorkspace:
            _ = try? policyStore?.remember(request: request, action: action, layer: .workspace)
        case .alwaysUser:
            _ = try? policyStore?.remember(request: request, action: action, layer: .user)
        }
    }

    private static func ordered(_ lhs: PendingApproval, before rhs: PendingApproval) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id < rhs.id
    }
}
