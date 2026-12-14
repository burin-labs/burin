#if canImport(Network)
import Foundation
import Network
import XCTest
@testable import BurinCompanionKit

final class CompanionConnectionTests: XCTestCase {
    private final class Peer: @unchecked Sendable {
        private let lock = NSLock()
        private var value: CompanionConnection?
        var connection: CompanionConnection? { lock.withLock { value } }
        func set(_ connection: CompanionConnection) { lock.withLock { value = connection } }
    }

    func testPeerCloseAfterARealFrameReportsTheLinkClosed() throws {
        try checkPeerTermination(.closeFrame)
    }

    func testPeerEndOfStreamAfterARealFrameReportsTheLinkClosed() throws {
        try checkPeerTermination(.endOfStream)
    }

    func testPeerCancellationAfterARealFrameReportsTheLinkClosed() throws {
        try checkPeerTermination(.cancel)
    }

    private enum Termination { case closeFrame, endOfStream, cancel }

    private func checkPeerTermination(_ termination: Termination) throws {
        let listening = expectation(description: "listener ready")
        let received = expectation(description: "known frame reached the device")
        let closeSent = expectation(description: "peer sent a WebSocket close")
        let closed = expectation(description: "device observed close")
        closed.assertForOverFulfill = true
        let peer = Peer()
        let payload = Data("known nonempty frame".utf8)
        let listener = try NWListener(using: CompanionConnection.parameters(), on: .any)
        listener.stateUpdateHandler = { state in
            if case .ready = state { listening.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            let host = CompanionConnection(connection: connection)
            peer.set(host)
            host.start { [weak host] event in
                if case .frame(let data) = event { host?.send(frame: data) }
            }
        }
        listener.start(queue: DispatchQueue(label: "draw.connection.test"))
        defer { listener.cancel(); peer.connection?.close() }
        wait(for: [listening], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        let url = try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port.rawValue)/"))
        let device = CompanionConnection(endpoint: .url(url))
        defer { device.close() }
        device.start { [weak device] event in
            switch event {
            case .frame(let data):
                XCTAssertEqual(data, payload)
                received.fulfill()
            case .closed: closed.fulfill()
            case .ready: device?.send(frame: payload)
            }
        }
        wait(for: [received], timeout: 5)
        let host = try XCTUnwrap(peer.connection)
        guard case .ready = device.connection.state, case .ready = host.connection.state else {
            return XCTFail("positive read is unavailable: device=\(device.connection.state), host=\(host.connection.state)")
        }
        if termination == .cancel {
            host.close()
            closeSent.fulfill()
        } else {
            let context = termination == .closeFrame
                ? NWConnection.ContentContext(identifier: "peer close", metadata: [NWProtocolWebSocket.Metadata(opcode: .close)])
                : .finalMessage
            host.connection.send(content: termination == .closeFrame ? Data() : nil, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                XCTAssertNil(error)
                closeSent.fulfill()
            })
        }
        wait(for: [closeSent, closed], timeout: 5)
    }
}
#endif
