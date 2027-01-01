import Foundation
import BurinHostCoreBindings
import XCTest
@testable import BurinCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class SessionInputTransferTests: XCTestCase {
    private func inputs() throws -> HostSessionInputs {
        let inputs = HostSessionInputs(mayOpenSavedCredentials: false)
        let spec = try inputs.draft(name: "SERVICE_KEY", kind: .secret, retention: .session, websites: [], nowMs: 0)
        _ = try inputs.put(spec: spec, value: "private-control-canary", replace: false, nowMs: 0)
        return inputs
    }

    func testTransferUsesThePrivateTransportAndRequiresAnAcknowledgement() async throws {
        let transport = PrivateInputHTTPFixture(response: #"{"applied":false}"#)
        let client = LocalAgentServerClient(baseURL: URL(string: "https://agent.example.test")!, apiKey: "test-token", httpClient: transport)
        try await client.synchronizeSessionInputs(inputs(), sessionID: "session-1")
        let requests = transport.requests.withLock { $0 }
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url?.path, "/v1/sessions/session-1/inputs")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        XCTAssertFalse(request.httpShouldHandleCookies)
        let body = try JSONDecoder().decode(ACPValue.self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(body.objectValue?["kind"]?.stringValue, "sync")
        let snapshot = try XCTUnwrap(body.objectValue?["snapshot"]?.objectValue)
        XCTAssertFalse(snapshot["sourceId"]?.stringValue?.isEmpty ?? true)
        XCTAssertEqual(snapshot["inputs"]?.arrayValue?.first?.objectValue?["value"]?.stringValue, "private-control-canary")
        let incomplete = PrivateInputHTTPFixture(response: "{}")
        let refusing = LocalAgentServerClient(baseURL: URL(string: "http://127.0.0.1:8787")!, httpClient: incomplete)
        do {
            try await refusing.synchronizeSessionInputs(inputs(), sessionID: "session-1")
            XCTFail("An incomplete acknowledgement must block the next message")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("private-control-canary"))
        }
    }

    func testUnsafeDestinationsAreRefusedBeforeAnyRequest() async throws {
        let destinations: [(String, String?)] = [("http://agent.example.test", "test-token"), ("https://agent.example.test", nil)]
        for (url, token) in destinations {
            let transport = PrivateInputHTTPFixture(response: #"{"applied":true}"#)
            let client = LocalAgentServerClient(baseURL: URL(string: url)!, apiKey: token, httpClient: transport)
            do {
                try await client.synchronizeSessionInputs(inputs(), sessionID: "session-1")
                XCTFail("Remote private input transfers need authenticated HTTPS")
            } catch {
                XCTAssertTrue(transport.requests.withLock { $0.isEmpty })
            }
        }
    }
}

private final class PrivateInputHTTPFixture: HarnAgentsHTTPClient, @unchecked Sendable {
    let requests = MutexBox<[URLRequest]>(initialState: [])
    let response: String
    init(response: String) { self.response = response }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        XCTFail("Private inputs must use the transport that refuses redirects")
        throw HarnVMError.sessionInputTransferFailed
    }

    func privateInputData(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.withLock { $0.append(request) }
        return (Data(response.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
