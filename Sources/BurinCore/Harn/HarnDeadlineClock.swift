import Foundation

struct HarnDeadlineClock: Sendable {
    enum Scope: Hashable, Sendable {
        case turn
        case request(String)
        case cancellationGrace
        case cancellationKill
    }

    typealias Wait = @Sendable () async throws -> Void
    struct Cancellation: Sendable {
        let cancel: @Sendable () -> Void
    }
    let schedule: @Sendable (TimeInterval, Scope, @escaping @Sendable () -> Void) -> Cancellation

    func deadline(_ seconds: TimeInterval, _ scope: Scope) -> Wait {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let cancellation = schedule(seconds, scope) {
            continuation.yield(())
            continuation.finish()
        }
        return {
            defer {
                cancellation.cancel()
                continuation.finish()
            }
            var iterator = stream.makeAsyncIterator()
            guard await iterator.next() != nil else { throw CancellationError() }
            try Task.checkCancellation()
        }
    }

    static let system = HarnDeadlineClock { seconds, _, fire in
        let item = DispatchWorkItem(block: fire)
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
        let owned = MutexBox(initialState: item)
        return Cancellation { owned.withLock { $0.cancel() } }
    }
}
