import Foundation

/// A cancelled caller stops waiting without cancelling a shared producer.
/// This keeps Stop responsive while another surface still needs the catalog.
public func sharedTaskValue<Value: Sendable, Failure: Error>(
    of task: Task<Value, Failure>
) async throws -> Value {
    let waiter = SharedTaskWaiter<Value>()
    return try await withTaskCancellationHandler {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            guard waiter.register(continuation) else { return }
            Task {
                do {
                    waiter.finish(.success(try await task.value))
                } catch {
                    waiter.finish(.failure(error))
                }
            }
        }
    } onCancel: {
        waiter.finish(.failure(CancellationError()))
    }
}

private final class SharedTaskWaiter<Value: Sendable>: Sendable {
    private enum State {
        case pending(CheckedContinuation<Value, Error>?)
        case finished(Result<Value, Error>)
    }
    private let state = MutexBox<State>(initialState: .pending(nil))

    func register(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        let finished = state.withLock { state -> Result<Value, Error>? in
            switch state {
            case .pending:
                state = .pending(continuation)
                return nil
            case .finished(let result):
                return result
            }
        }
        if let finished {
            continuation.resume(with: finished)
            return false
        }
        return true
    }

    func finish(_ result: Result<Value, Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<Value, Error>? in
            guard case .pending(let continuation) = state else { return nil }
            state = .finished(result)
            return continuation
        }
        continuation?.resume(with: result)
    }
}
