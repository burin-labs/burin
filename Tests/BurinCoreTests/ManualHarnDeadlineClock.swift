import Foundation
@testable import BurinCore

final class ManualHarnDeadlineClock: Sendable {
    private struct Entry {
        let scope: HarnDeadlineClock.Scope
        let fire: @Sendable () -> Void
    }

    private struct State {
        var closed = false
        var entries: [UUID: Entry] = [:]
        var timeouts: [HarnDeadlineClock.Scope: [TimeInterval]] = [:]
    }

    private let state = MutexBox(initialState: State())

    var clock: HarnDeadlineClock {
        HarnDeadlineClock { [self] seconds, scope, fire in
            let id = UUID()
            state.withLock { state in
                state.timeouts[scope, default: []].append(seconds)
                if !state.closed { state.entries[id] = Entry(scope: scope, fire: fire) }
            }
            return HarnDeadlineClock.Cancellation { [self] in state.withLock { $0.entries[id] = nil } }
        }
    }

    func timeouts(for scope: HarnDeadlineClock.Scope) -> [TimeInterval] {
        state.withLock { $0.timeouts[scope, default: []] }
    }

    func expireTurn() -> Int { expire { $0 == .turn } }

    func expireCancellationGrace() -> Int { expire { $0 == .cancellationGrace } }

    func expireCancellationKill() -> Int { expire { $0 == .cancellationKill } }

    func expireRequests() -> Int {
        expire { if case .request = $0 { return true }; return false }
    }

    func expireRequest(_ method: String) -> Int { expire { $0 == .request(method) } }

    func close() {
        state.withLock { state in
            state.closed = true
            state.entries.removeAll()
        }
    }

    private func expire(_ matches: (HarnDeadlineClock.Scope) -> Bool) -> Int {
        let expired = state.withLock { state in
            var callbacks: [@Sendable () -> Void] = []
            for id in Array(state.entries.keys) {
                guard let entry = state.entries[id], matches(entry.scope) else { continue }
                callbacks.append(entry.fire)
                state.entries[id] = nil
            }
            return callbacks
        }
        for fire in expired { fire() }
        return expired.count
    }
}
