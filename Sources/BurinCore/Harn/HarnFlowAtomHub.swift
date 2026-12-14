import Foundation
import CollaborationEngine

public final class HarnFlowAtomHub: @unchecked Sendable {
    public static let shared = HarnFlowAtomHub()

    public typealias Listener = @Sendable (FlowAtomEvent) -> Void

    private struct Registration {
        let projectRoot: String?
        let listener: Listener
    }

    private let lock = NSLock()
    private var pending: [FlowAtomEvent] = []
    private var registrations: [UUID: Registration] = [:]

    public init() {}

    @discardableResult
    public func register(projectRoot: String? = nil, listener: @escaping Listener) -> UUID {
        let id = UUID()
        let normalizedRoot = projectRoot.map(Self.normalizedPath)
        let registration = Registration(projectRoot: normalizedRoot, listener: listener)
        let buffered: [FlowAtomEvent]

        lock.lock()
        registrations[id] = registration
        buffered = pending.filter { Self.matches(event: $0, projectRoot: normalizedRoot) }
        pending.removeAll { event in Self.matches(event: event, projectRoot: normalizedRoot) }
        lock.unlock()

        for event in buffered {
            listener(event)
        }
        return id
    }

    public func unregister(_ id: UUID) {
        lock.lock()
        registrations.removeValue(forKey: id)
        lock.unlock()
    }

    public func emit(_ event: FlowAtomEvent) {
        let listeners: [Listener]
        lock.lock()
        listeners = registrations.values
            .filter { Self.matches(event: event, projectRoot: $0.projectRoot) }
            .map(\.listener)
        if listeners.isEmpty {
            pending.append(event)
        }
        lock.unlock()

        for listener in listeners {
            listener(event)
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

    private static func matches(event: FlowAtomEvent, projectRoot: String?) -> Bool {
        guard let projectRoot, event.path.hasPrefix("/") else { return true }
        return normalizedPath(event.path).hasPrefix(projectRoot + "/")
            || normalizedPath(event.path) == projectRoot
    }

    private static func normalizedPath(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}
