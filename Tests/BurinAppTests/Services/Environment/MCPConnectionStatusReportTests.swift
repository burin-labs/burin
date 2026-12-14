import XCTest
@testable import BurinApp

final class MCPConnectionStatusReportTests: XCTestCase {
    func testStatusReportDecodesSnakeCaseDisplayIdentity() throws {
        let status = try HarnMCPStatusReport.decode(output: """
        {
          "schema_version": 3,
          "manifest": "/tmp/project/harn.toml",
          "servers": [
            {
              "name": "linear",
              "transport": "http",
              "state": "connected",
              "url": "https://mcp.linear.app/mcp",
              "lazy": false,
              "tools": null,
              "resources": null,
              "prompts": null,
              "last_error": null,
              "token_expires_at_unix": 4102444800,
              "token_client_id": "client-id",
              "token_issuer": "https://auth.example.com",
              "display_identity": "Jane Doe <jane@acme.com> - Acme"
            }
          ]
        }
        """)

        XCTAssertEqual(status.state, "connected")
        XCTAssertEqual(status.displayIdentity, "Jane Doe <jane@acme.com> - Acme")
        XCTAssertEqual(status.tokenExpiresAt?.timeIntervalSince1970, 4_102_444_800)
    }

    func testStatusMapperStoresIdentityOnlyForConnectedStatus() throws {
        var server = MCPServerConfig()
        server.name = "linear"
        server.transport = .http
        server.connectionState = .connected
        server.isOAuthConnected = true
        server.statusMessage = SettingsL10n.MCP.connectedLocally
        server.identityString = "Stale User <stale@example.com>"

        let connected = MCPConnectionStatusMapper.apply(
            status: try status(state: "connected", displayIdentity: "Jane Doe <jane@acme.com> - Acme"),
            to: server
        )
        XCTAssertEqual(connected.connectionState, .connected)
        XCTAssertEqual(connected.identityString, "Jane Doe <jane@acme.com> - Acme")

        let needsAuth = MCPConnectionStatusMapper.apply(
            status: try status(state: "auth_required", displayIdentity: nil),
            to: connected
        )
        XCTAssertEqual(needsAuth.connectionState, .needsAuth)
        XCTAssertNil(needsAuth.identityString)

        let error = MCPConnectionStatusMapper.apply(
            status: try status(
                state: "error",
                displayIdentity: "Should not survive",
                lastError: "token expired"
            ),
            to: connected
        )
        XCTAssertEqual(error.connectionState, .error)
        XCTAssertEqual(error.lastError, "token expired")
        XCTAssertNil(error.identityString)
    }

    private func status(
        state: String,
        displayIdentity: String?,
        lastError: String? = nil
    ) throws -> HarnMCPStatusServer {
        let server: [String: Any] = [
            "name": "linear",
            "transport": "http",
            "state": state,
            "url": "https://mcp.linear.app/mcp",
            "lazy": false,
            "tools": NSNull(),
            "resources": NSNull(),
            "prompts": NSNull(),
            "last_error": (lastError as Any?) ?? NSNull(),
            "token_expires_at_unix": NSNull(),
            "token_client_id": NSNull(),
            "token_issuer": NSNull(),
            "display_identity": (displayIdentity as Any?) ?? NSNull()
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            "schema_version": 3,
            "manifest": "/tmp/project/harn.toml",
            "servers": [server]
        ])
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        return try HarnMCPStatusReport.decode(output: json)
    }
}
