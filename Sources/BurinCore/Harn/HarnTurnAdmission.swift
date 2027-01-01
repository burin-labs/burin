import Foundation

/// Stop and deadlines govern a turn even while its executable is being prepared.
final class HarnTurnAdmission: @unchecked Sendable {
    private struct State {
        var id: UUID?
        var stopped = false
        var retired = false
        var isParentWanted: (@Sendable () -> Bool)?
    }

    private let state = MutexBox(initialState: State())

    var currentID: UUID? { state.withLock { $0.id } }
    var isRetired: Bool { state.withLock { $0.retired } }

    func begin() throws {
        try state.withLock {
            guard !$0.retired else { throw HarnVMError.cancelled }
            $0.id = UUID()
            $0.stopped = false
        }
    }

    func finish() { state.withLock { $0.id = nil } }
    func retire() { state.withLock { $0.retired = true } }

    @discardableResult
    func stop(_ id: UUID?, retire: Bool = false) -> Bool {
        state.withLock {
            guard let id, $0.id == id else { return false }
            $0.stopped = true
            $0.retired = $0.retired || retire
            return true
        }
    }

    func accepts(_ id: UUID?) -> Bool {
        state.withLock { $0.id == id && !$0.stopped && !$0.retired }
    }

    /// For a run that another one started, as with `run_pipeline`.
    func belongs(to parent: (@Sendable () -> Bool)?) { state.withLock { $0.isParentWanted = parent } }

    /// Whether the turn may still change anything: it goes on, and so does the one it belongs to.
    func isWanted(_ id: UUID?) -> Bool {
        accepts(id) && state.withLock { $0.isParentWanted }?() != false
    }

    /// The launch/write either precedes an accepted Stop or refuses after it.
    func perform<T>(for id: UUID?, _ operation: () throws -> T) throws -> T {
        try state.withLock {
            guard $0.id == id, !$0.stopped, !$0.retired else { throw HarnVMError.cancelled }
            return try operation()
        }
    }
}
