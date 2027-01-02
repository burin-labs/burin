#if canImport(Network)
import Foundation
import Network

/// One WebSocket link carrying binary frames: two plaintext handshake frames,
/// then `SecureChannel`-sealed `CompanionMessage`s. Both the IDE
/// listener and the iPad client wrap their `NWConnection` in this type.
public final class CompanionConnection: @unchecked Sendable {
    public enum Event: Sendable {
        case ready
        /// One whole WebSocket frame: a handshake frame or a sealed message.
        case frame(Data)
        /// Nobody has answered yet. The connection keeps trying, so `ready`
        /// can still follow.
        case unreachable
        case closed(String?)
    }

    public let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var handler: (@Sendable (Event) -> Void)?
    private var closed = false

    /// WebSocket parameters shared by the listener and the client.
    public static func parameters() -> NWParameters {
        let parameters = NWParameters.tcp
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        websocket.maximumMessageSize = CompanionWire.maxFrameBytes
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
        parameters.includePeerToPeer = true
        return parameters
    }

    public init(connection: NWConnection, label: String = "burin.companion.connection") {
        self.connection = connection
        self.queue = DispatchQueue(label: label)
    }

    public convenience init(endpoint: NWEndpoint) {
        self.init(connection: NWConnection(to: endpoint, using: Self.parameters()))
    }

    /// Reports `unreachable` once when nobody answers within `patience` seconds.
    public func start(patience: TimeInterval = 8, _ handler: @escaping @Sendable (Event) -> Void) {
        lock.withLock { self.handler = handler }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.emit(.ready)
                self.receiveNext()
            case .failed(let error):
                self.finish(error.localizedDescription)
            case .cancelled:
                self.finish(nil)
            case .waiting:
                // The system does not try a refused address again by itself.
                self.queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                    guard let self, case .waiting = self.connection.state else { return }
                    self.connection.restart()
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        // A Mac found through Bonjour that does not answer stays in `preparing`
        // and never reaches `waiting`, so only the clock can tell.
        queue.asyncAfter(deadline: .now() + patience) { [weak self] in
            guard let self else { return }
            switch self.connection.state {
            case .preparing, .waiting: self.emit(.unreachable)
            default: break
            }
        }
    }

    /// Sends one frame. With `thenClose`, the connection closes only after the
    /// frame is handed to the network, so a final refusal reaches the peer
    /// instead of being discarded by an immediate cancel.
    public func send(frame data: Data, thenClose: Bool = false) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "frame", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.finish(error.localizedDescription)
            } else if thenClose {
                self?.close()
            }
        })
    }

    public func close() {
        connection.cancel()
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let error {
                self.finish(error.localizedDescription)
                return
            }
            if let data, !data.isEmpty {
                self.emit(.frame(data))
            }
            self.receiveNext()
        }
    }

    private func emit(_ event: Event) {
        let handler = lock.withLock { self.handler }
        handler?(event)
    }

    private func finish(_ reason: String?) {
        let shouldEmit = lock.withLock { () -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        guard shouldEmit else { return }
        emit(.closed(reason))
        connection.cancel()
    }
}
#endif
