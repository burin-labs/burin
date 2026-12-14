import Foundation
import CollaborationEngine

/// Messages for the canvas collaboration sync protocol.
/// The server acts as a dumb relay + persistent op store.
/// All conflict resolution happens client-side via LWW register merges.
///
/// This follows the same relay pattern as the text collaboration protocol
/// defined in CollaborationEngine/Sync/SyncProtocol.swift.
public enum CanvasSyncMessage: Codable, Sendable {
    /// Client pushes local operations to the server.
    case pushOps(canvasId: String, ops: [CanvasOp])

    /// Server broadcasts remote operations to other clients.
    case remoteOps(canvasId: String, ops: [CanvasOp])

    /// Client requests ops since a given clock value (catch-up on reconnect).
    case requestOps(canvasId: String, sinceClock: UInt64)

    /// Server sends full snapshot (for initial load or if oplog is too old).
    case fullSnapshot(canvasId: String, document: CanvasDocumentData)

    /// Presence: cursor position and user identity for live collaboration.
    case presence(
        canvasId: String,
        siteId: String,
        userName: String,
        cursorX: Double?,
        cursorY: Double?
    )
}
