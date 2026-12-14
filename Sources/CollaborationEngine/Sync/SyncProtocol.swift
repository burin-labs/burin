import Foundation

// MARK: - Sync protocol for CRDT document synchronization
//
// Generic sync message envelope used by both TextCRDT and canvas CRDTs.
// The server acts as a dumb relay — it forwards messages without parsing CRDT payloads.

/// A payload for synchronizing CRDT state between peers.
public struct SyncPayload: Codable, Sendable {
    /// Operations the recipient hasn't seen.
    public let ops: [TextOp]

    /// The sender's full state vector.
    public let senderState: [String: UInt64]

    public init(ops: [TextOp], senderState: [String: UInt64]) {
        self.ops = ops
        self.senderState = senderState
    }
}

// MARK: - Sync extensions on TextCRDT

extension TextCRDT {

    /// Generate a sync payload containing ops that the peer hasn't seen.
    ///
    /// - Parameter peerState: The peer's state vector (site → max counter).
    /// - Returns: A payload with missing ops + our state vector, or nil if fully synced.
    public func generateSyncPayload(for peerState: [String: UInt64]) -> SyncPayload? {
        let missingOps = opLog.filter { op in
            let peerClock = peerState[op.site] ?? 0
            return op.counter > peerClock
        }

        if missingOps.isEmpty {
            return nil
        }

        return SyncPayload(ops: missingOps, senderState: stateVector)
    }

    /// Apply a sync payload from a peer. Returns visible changes for the editor.
    ///
    /// Operations are applied in causal order (sorted by counter).
    public mutating func applySyncPayload(_ payload: SyncPayload) -> [VisibleChange] {
        var allChanges: [VisibleChange] = []

        // Sort ops by counter to maintain causal order
        let sortedOps = payload.ops.sorted { $0.counter < $1.counter }

        for op in sortedOps {
            let changes = applyRemote(op)
            allChanges.append(contentsOf: changes)
        }

        return allChanges
    }
}

// MARK: - Generic sync message envelope

/// Generic sync message types for WebSocket communication.
/// Used by both text collaboration and canvas collaboration.
public enum CollabMessageType: String, Codable, Sendable {
    case join
    case leave
    case op
    case syncRequest = "sync_request"
    case syncResponse = "sync_response"
    case snapshot
    case awareness
    case gcRequest = "gc"
    case gcAck = "gc_ack"
    case peerJoined = "peer_joined"
    case peerLeft = "peer_left"
    case peerAwareness = "peer_awareness"
    case locked
    case unlocked
    case requestSnapshot = "request_snapshot"
    case joined
    case remoteOp = "remote_op"
    case error
    case ping
    case pong
}

/// Peer information for the collaboration session.
public struct CollabPeer: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let color: String

    public init(id: String, name: String, color: String) {
        self.id = id
        self.name = name
        self.color = color
    }
}

/// Cursor position for awareness sharing.
public struct CursorInfo: Codable, Sendable, Equatable {
    public let line: Int
    public let col: Int

    public init(line: Int, col: Int) {
        self.line = line
        self.col = col
    }
}

/// Selection range for awareness sharing.
public struct SelectionInfo: Codable, Sendable, Equatable {
    public let anchor: Int
    public let head: Int

    public init(anchor: Int, head: Int) {
        self.anchor = anchor
        self.head = head
    }
}
