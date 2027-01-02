import BurinCompanionKit
import Network
import XCTest

final class CompanionUnreachableTests: XCTestCase {
    /// The Mac's port is closed when the iPad connects and opens afterwards:
    /// the iPad hears that nobody answers, then connects without a new attempt.
    func testAConnectionReportsAClosedPortAndReachesItOnceItOpens() throws {
        let closed = try listen(on: .any)
        let port = try XCTUnwrap(closed.port)
        let gone = expectation(description: "port closed")
        closed.stateUpdateHandler = { if case .cancelled = $0 { gone.fulfill() } }
        closed.cancel()
        wait(for: [gone], timeout: 5)

        let unreachable = expectation(description: "nobody answers")
        let ready = expectation(description: "connected")
        let url = try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port.rawValue)/"))
        let device = CompanionConnection(endpoint: .url(url))
        defer { device.close() }
        device.start(patience: 0.5) { event in
            switch event {
            case .unreachable: unreachable.fulfill()
            case .ready: ready.fulfill()
            case .frame, .closed: break
            }
        }
        wait(for: [unreachable], timeout: 5)

        let opened = try listen(on: port)
        defer { opened.cancel() }
        wait(for: [ready], timeout: 10)
    }

    private func listen(on port: NWEndpoint.Port) throws -> NWListener {
        let parameters = CompanionConnection.parameters()
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: port)
        let listening = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { listening.fulfill() } }
        listener.newConnectionHandler = { $0.start(queue: .global()) }
        listener.start(queue: .global())
        wait(for: [listening], timeout: 5)
        return listener
    }
}
