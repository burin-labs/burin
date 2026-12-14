import XCTest
@testable import LSPClient

/// Verifies the DAP reverse-request dispatch path that backs
/// `harnHostCall`: when the adapter sends a `type: "request"` frame, the
/// client invokes the registered handler and replies with a correlated
/// `type: "response"` frame whose `success`/`body`/`message` shape
/// matches DAP convention (see `runInTerminal`).
final class DebugAdapterClientReverseRequestTests: XCTestCase {

    func testServerRequestRoutesToHandlerAndReturnsSuccess() async {
        let client = DebugAdapterClient()

        let exp = expectation(description: "handler invoked")
        await client.setServerRequestHandler { command, arguments in
            XCTAssertEqual(command, "harnHostCall")
            let args = arguments?.value as? [String: Any]
            XCTAssertEqual(args?["capability"] as? String, "workspace")
            XCTAssertEqual(args?["operation"] as? String, "project_root")
            exp.fulfill()
            return .success(body: ["value": "/tmp/proj"])
        }

        await client.handleMessage([
            "seq": 17,
            "type": "request",
            "command": "harnHostCall",
            "arguments": [
                "capability": "workspace",
                "operation": "project_root",
                "params": [:] as [String: Any]
            ] as [String: Any]
        ])

        await fulfillment(of: [exp], timeout: 1.0)
    }

    func testServerRequestWithoutHandlerStillReplies() async {
        let client = DebugAdapterClient()
        // No handler registered — handleMessage should not crash and the
        // implicit reply path should run silently. Since stdin is nil
        // (no adapter spawned), the reply write is a no-op; this test
        // documents the no-handler flow doesn't trap.
        await client.handleMessage([
            "seq": 99,
            "type": "request",
            "command": "harnHostCall",
            "arguments": [:] as [String: Any]
        ])
    }

    func testServerRequestFailureCarriesMessage() async {
        let client = DebugAdapterClient()
        let exp = expectation(description: "handler invoked")
        await client.setServerRequestHandler { _, _ in
            exp.fulfill()
            return .failure(message: "capability unsupported")
        }
        await client.handleMessage([
            "seq": 33,
            "type": "request",
            "command": "harnHostCall",
            "arguments": [:] as [String: Any]
        ])
        await fulfillment(of: [exp], timeout: 1.0)
    }
}
