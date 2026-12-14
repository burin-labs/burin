import BurinCore
import Foundation

struct StreamingPresentationMetrics: Equatable, Sendable {
    var receivedChunkCount = 0
    var flushCount = 0
    var maxBufferedChunkCount = 0
}

/// Diagnostic projection of the delegate-owned streaming presentation policy.
enum StreamingPresentationDiagnostics {
    private static let metrics = MutexBox(initialState: StreamingPresentationMetrics())

    static func recordReceivedChunk(bufferedChunkCount: Int) {
        metrics.withLock { metrics in
            metrics.receivedChunkCount += 1
            metrics.maxBufferedChunkCount = max(metrics.maxBufferedChunkCount, bufferedChunkCount)
        }
    }

    static func recordFlush(chunkCount: Int) {
        guard chunkCount > 0 else { return }
        metrics.withLock { $0.flushCount += 1 }
    }

    static func snapshot() -> StreamingPresentationMetrics {
        metrics.withLock { $0 }
    }

    static func reset() {
        metrics.withLock { $0 = StreamingPresentationMetrics() }
    }
}

/// Thread-safe ordered buffer between provider callbacks and the main-actor
/// conversation tree. It owns the scheduling flag so one transport burst
/// creates at most one pending main-queue flush.
final class StreamingPresentationBuffer: Sendable {
    struct Batch {
        let nodeOrder: [UUID]
        let deltas: [UUID: [String]]
        let chunkCount: Int
    }

    private struct State {
        var pendingDeltas: [UUID: [String]] = [:]
        var pendingNodeOrder: [UUID] = []
        var pendingChunkCount = 0
        var flushScheduled = false
    }

    private let state = MutexBox(initialState: State())

    /// Returns true only when the caller owns scheduling the next flush.
    func enqueue(_ delta: String, nodeID: UUID) -> Bool {
        state.withLock { state in
            if state.pendingDeltas[nodeID] == nil {
                state.pendingNodeOrder.append(nodeID)
                state.pendingDeltas[nodeID] = []
            }
            state.pendingDeltas[nodeID]?.append(delta)
            state.pendingChunkCount += 1
            StreamingPresentationDiagnostics.recordReceivedChunk(
                bufferedChunkCount: state.pendingChunkCount
            )
            guard !state.flushScheduled else { return false }
            state.flushScheduled = true
            return true
        }
    }

    /// Node creation is queued separately; retain text until its entry exists.
    func drain(where isReady: (UUID) -> Bool) -> Batch {
        state.withLock { state in
            var nodeOrder: [UUID] = []
            var deltas: [UUID: [String]] = [:]
            var chunkCount = 0
            var retainedOrder: [UUID] = []
            for nodeID in state.pendingNodeOrder {
                guard isReady(nodeID) else {
                    retainedOrder.append(nodeID)
                    continue
                }
                let chunks = state.pendingDeltas.removeValue(forKey: nodeID) ?? []
                nodeOrder.append(nodeID)
                deltas[nodeID] = chunks
                chunkCount += chunks.count
            }
            state.pendingNodeOrder = retainedOrder
            state.pendingChunkCount -= chunkCount
            state.flushScheduled = false
            return Batch(nodeOrder: nodeOrder, deltas: deltas, chunkCount: chunkCount)
        }
    }
}
