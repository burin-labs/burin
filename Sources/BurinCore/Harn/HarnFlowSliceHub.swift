import Foundation
import CollaborationEngine

/// In-process broadcast hub for slice review traffic between the Harn VM and
/// the BurinApp UI. Mirrors `HarnFlowAtomHub` for the slice-review surface:
///
/// - `HarnHostServer` calls `emitProposed` / `emitUpdated` / `emitWithdrawn`
///   when the Ship Captain sends `flow/slice_*` notifications, and registers a
///   `decisionSink` so reviewer decisions can be forwarded back to the VM.
/// - `FlowSliceService` (BurinApp) registers a listener to receive slice
///   events and calls `submitDecision` to forward Accept/Request-Changes/Defer
///   actions to whichever bridge owns that project root.
///
/// The hub buffers slice events emitted before any listener is registered and
/// replays them in causal order on registration, so the UI does not miss
/// proposals delivered while the project sidebar tab was inactive.
public final class HarnFlowSliceHub: @unchecked Sendable {
    public static let shared = HarnFlowSliceHub()

    public enum Event: Sendable, Equatable {
        case proposed(FlowSliceProposal)
        case updated(FlowSliceProposal)
        case withdrawn(sliceId: String, reason: String?)

        public var sliceId: String {
            switch self {
            case .proposed(let proposal), .updated(let proposal):
                return proposal.id
            case .withdrawn(let sliceId, _):
                return sliceId
            }
        }

        public var projectRoot: String? {
            switch self {
            case .proposed(let proposal), .updated(let proposal):
                return proposal.projectRoot
            case .withdrawn:
                return nil
            }
        }
    }

    public typealias Listener = @Sendable (Event) -> Void
    public typealias DecisionSink = @Sendable (FlowSliceDecision) -> Void
    public typealias ConflictDecisionSink = @Sendable (FlowConflictDecision) -> Void

    private struct Registration {
        let projectRoot: String?
        let listener: Listener
    }

    private struct DecisionRegistration {
        let projectRoot: String?
        let sink: DecisionSink
    }

    private struct ConflictDecisionRegistration {
        let projectRoot: String?
        let sink: ConflictDecisionSink
    }

    private let lock = NSLock()
    private var pending: [Event] = []
    private var listeners: [UUID: Registration] = [:]
    private var decisionSinks: [UUID: DecisionRegistration] = [:]
    private var conflictDecisionSinks: [UUID: ConflictDecisionRegistration] = [:]

    public init() {}

    @discardableResult
    public func register(
        projectRoot: String? = nil,
        listener: @escaping Listener
    ) -> UUID {
        let id = UUID()
        let normalizedRoot = projectRoot.map(Self.normalizedPath)
        let buffered: [Event]

        lock.lock()
        listeners[id] = Registration(projectRoot: normalizedRoot, listener: listener)
        buffered = pending.filter { Self.matches(event: $0, projectRoot: normalizedRoot) }
        pending.removeAll { Self.matches(event: $0, projectRoot: normalizedRoot) }
        lock.unlock()

        for event in buffered {
            listener(event)
        }
        return id
    }

    public func unregister(_ id: UUID) {
        lock.lock()
        listeners.removeValue(forKey: id)
        decisionSinks.removeValue(forKey: id)
        conflictDecisionSinks.removeValue(forKey: id)
        lock.unlock()
    }

    @discardableResult
    public func registerDecisionSink(
        projectRoot: String? = nil,
        sink: @escaping DecisionSink
    ) -> UUID {
        let id = UUID()
        let normalizedRoot = projectRoot.map(Self.normalizedPath)
        lock.lock()
        decisionSinks[id] = DecisionRegistration(projectRoot: normalizedRoot, sink: sink)
        lock.unlock()
        return id
    }

    @discardableResult
    public func registerConflictDecisionSink(
        projectRoot: String? = nil,
        sink: @escaping ConflictDecisionSink
    ) -> UUID {
        let id = UUID()
        let normalizedRoot = projectRoot.map(Self.normalizedPath)
        lock.lock()
        conflictDecisionSinks[id] = ConflictDecisionRegistration(projectRoot: normalizedRoot, sink: sink)
        lock.unlock()
        return id
    }

    public func emitProposed(_ proposal: FlowSliceProposal) {
        broadcast(.proposed(proposal))
    }

    public func emitUpdated(_ proposal: FlowSliceProposal) {
        broadcast(.updated(proposal))
    }

    public func emitWithdrawn(sliceId: String, reason: String? = nil) {
        broadcast(.withdrawn(sliceId: sliceId, reason: reason))
    }

    public func submitDecision(_ decision: FlowSliceDecision, projectRoot: String? = nil) {
        let normalizedRoot = projectRoot.map(Self.normalizedPath)
        let sinks: [DecisionSink]
        lock.lock()
        sinks = decisionSinks.values
            .filter { Self.matches(decisionRoot: $0.projectRoot, target: normalizedRoot) }
            .map(\.sink)
        lock.unlock()
        for sink in sinks {
            sink(decision)
        }
    }

    public func submitConflictDecision(_ decision: FlowConflictDecision, projectRoot: String? = nil) {
        let normalizedRoot = projectRoot.map(Self.normalizedPath)
        let sinks: [ConflictDecisionSink]
        lock.lock()
        sinks = conflictDecisionSinks.values
            .filter { Self.matches(decisionRoot: $0.projectRoot, target: normalizedRoot) }
            .map(\.sink)
        lock.unlock()
        for sink in sinks {
            sink(decision)
        }
    }

    public func bufferedCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    public func removeAllBufferedEvents() {
        lock.lock()
        pending.removeAll()
        lock.unlock()
    }

    private func broadcast(_ event: Event) {
        let projectRoot = event.projectRoot.map(Self.normalizedPath)
        let normalized: Event
        if case .proposed(var proposal) = event {
            proposal = Self.normalize(proposal: proposal)
            normalized = .proposed(proposal)
        } else if case .updated(var proposal) = event {
            proposal = Self.normalize(proposal: proposal)
            normalized = .updated(proposal)
        } else {
            normalized = event
        }

        let matched: [Listener]
        lock.lock()
        matched = listeners.values
            .filter { Self.matches(event: normalized, projectRoot: $0.projectRoot, override: projectRoot) }
            .map(\.listener)
        if matched.isEmpty {
            pending.append(normalized)
        }
        lock.unlock()

        for listener in matched {
            listener(normalized)
        }
    }

    private static func normalize(proposal: FlowSliceProposal) -> FlowSliceProposal {
        guard let root = proposal.projectRoot else { return proposal }
        let normalizedRoot = normalizedPath(root)
        if normalizedRoot == root { return proposal }
        return FlowSliceProposal(
            id: proposal.id,
            intentId: proposal.intentId,
            projectRoot: normalizedRoot,
            title: proposal.title,
            summary: proposal.summary,
            state: proposal.state,
            captain: proposal.captain,
            atoms: proposal.atoms,
            conflicts: proposal.conflicts,
            invariants: proposal.invariants,
            requiredTests: proposal.requiredTests,
            approvalChain: proposal.approvalChain,
            receipts: proposal.receipts,
            createdAt: proposal.createdAt,
            updatedAt: proposal.updatedAt
        )
    }

    private static func matches(
        event: Event,
        projectRoot: String?,
        override: String? = nil
    ) -> Bool {
        let eventRoot = override ?? event.projectRoot.map(normalizedPath)
        guard let listenerRoot = projectRoot else { return true }
        guard let eventRoot else { return true }
        return eventRoot == listenerRoot
            || eventRoot.hasPrefix(listenerRoot + "/")
            || listenerRoot.hasPrefix(eventRoot + "/")
    }

    private static func matches(decisionRoot: String?, target: String?) -> Bool {
        guard let decisionRoot else { return true }
        guard let target else { return true }
        return decisionRoot == target
            || decisionRoot.hasPrefix(target + "/")
            || target.hasPrefix(decisionRoot + "/")
    }

    private static func normalizedPath(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}
