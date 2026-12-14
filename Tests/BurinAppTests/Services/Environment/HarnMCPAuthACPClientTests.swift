import Foundation
import XCTest
@testable import BurinCore
@testable import BurinApp

final class HarnMCPAuthACPClientTests: XCTestCase {
    func testAuthorizationClientDrivesHarnACPMethods() async throws {
        let transport = ScriptedHarnMCPAuthACPTransport()
        let client = HarnMCPAuthACPClient(transport: transport)

        let authorization = try await client.authorize(
            serverURL: "https://mcp.example.com/mcp",
            redirectURI: "burin://mcp/oauth",
            clientID: "client-id",
            clientSecret: "client-secret",
            scopes: "read write"
        )
        XCTAssertEqual(authorization.state, "state-1")
        XCTAssertEqual(
            authorization.authorizeURL,
            "https://auth.example.com/authorize?state=state-1"
        )

        let completion = try await client.completeOAuthCallback(
            redirectURL: "burin://mcp/oauth?code=abc&state=state-1"
        )
        XCTAssertEqual(completion.expiresAt?.timeIntervalSince1970, 4_102_444_800)
        XCTAssertEqual(completion.displayIdentity, "Jane Doe <jane@acme.com> — Acme")

        let imported = try await client.importToken(
            serverURL: "https://mcp.example.com/mcp",
            token: LegacyLocalOAuthToken(
                accessToken: "access",
                refreshToken: "refresh",
                expiresAt: Date(timeIntervalSince1970: 4_102_444_900),
                tokenEndpoint: "https://auth.example.com/token",
                clientID: "client-id",
                clientSecret: "client-secret",
                resource: "https://mcp.example.com/mcp"
            )
        )
        XCTAssertEqual(imported.expiresAt?.timeIntervalSince1970, 4_102_444_900)
        XCTAssertEqual(imported.displayIdentity, "Imported User <imported@acme.com> - Acme")

        let catalog = try await client.catalog(params: .object([
            "allowlist": .object([
                "defaultEnabled": .bool(true),
                "items": .array([
                    .object([
                        "server": .string("github"),
                        "kind": .string("tool"),
                        "name": .string("create_issue"),
                        "enabled": .bool(false)
                    ])
                ])
            ]),
            "advertised": .object([
                "github": .array([
                    .object([
                        "kind": .string("tool"),
                        "name": .string("create_issue")
                    ])
                ])
            ])
        ]))
        XCTAssertEqual(catalog.servers.first?.name, "github")
        XCTAssertEqual(catalog.servers.first?.items.first?.kind, .tool)
        XCTAssertEqual(catalog.servers.first?.items.first?.enabled, false)

        assertRecordedRequests(transport.requests)
    }

    private func assertRecordedRequests(_ requests: [ScriptedHarnMCPAuthACPTransport.Request]) {
        XCTAssertEqual(requests.map(\.method), [
            "mcp/authorize",
            "mcp/oauth_callback",
            "mcp/import_token",
            "mcp/catalog"
        ])
        XCTAssertEqual(
            requests[0].params["url"]?.stringValue,
            "https://mcp.example.com/mcp"
        )
        XCTAssertEqual(
            requests[0].params["redirectUri"]?.stringValue,
            "burin://mcp/oauth"
        )
        XCTAssertEqual(requests[0].params["clientId"]?.stringValue, "client-id")
        XCTAssertEqual(requests[0].params["clientSecret"]?.stringValue, "client-secret")
        XCTAssertEqual(requests[0].params["scope"]?.stringValue, "read write")
        XCTAssertEqual(
            requests[1].params["redirectUrl"]?.stringValue,
            "burin://mcp/oauth?code=abc&state=state-1"
        )
        XCTAssertEqual(requests[2].params["accessToken"]?.stringValue, "access")
        XCTAssertEqual(requests[2].params["refreshToken"]?.stringValue, "refresh")
        XCTAssertEqual(
            requests[2].params["tokenEndpoint"]?.stringValue,
            "https://auth.example.com/token"
        )
        XCTAssertEqual(requests[2].params["expiresAt"]?.intValue, 4_102_444_900)
        XCTAssertEqual(
            requests[3].params["allowlist"]?.objectValue?["items"]?.arrayValue?.first?
                .objectValue?["server"]?.stringValue,
            "github"
        )
    }
}

private final class ScriptedHarnMCPAuthACPTransport: HarnMCPAuthACPTransport, @unchecked Sendable {
    struct Request {
        let method: String
        let params: [String: ACPValue]
        let timeoutSeconds: TimeInterval
    }

    private let storedRequests = MutexBox<[Request]>(initialState: [])

    var requests: [Request] {
        storedRequests.withLock { $0 }
    }

    func sendRequest(
        method: String,
        params: ACPValue,
        timeoutSeconds: TimeInterval
    ) async throws -> ACPValue {
        let object = params.objectValue ?? [:]
        storedRequests.withLock {
            $0.append(Request(method: method, params: object, timeoutSeconds: timeoutSeconds))
        }

        switch method {
        case "mcp/authorize":
            return .object([
                "authorizeUrl": .string("https://auth.example.com/authorize?state=state-1"),
                "state": .string("state-1")
            ])
        case "mcp/oauth_callback":
            return .object([
                "ok": .bool(true),
                "expiresAt": .int(4_102_444_800),
                "displayIdentity": .string("Jane Doe <jane@acme.com> — Acme")
            ])
        case "mcp/import_token":
            return .object([
                "ok": .bool(true),
                "expiresAt": object["expiresAt"] ?? .null,
                "displayIdentity": .string("Imported User <imported@acme.com> - Acme")
            ])
        case "mcp/catalog":
            return .object([
                "schemaVersion": .int(1),
                "defaultEnabled": .bool(true),
                "servers": .array([
                    .object([
                        "name": .string("github"),
                        "items": .array([
                            .object([
                                "kind": .string("tool"),
                                "name": .string("create_issue"),
                                "title": .string("Create issue"),
                                "description": .string("Create a GitHub issue"),
                                "enabled": .bool(false)
                            ])
                        ])
                    ])
                ])
            ])
        default:
            throw MCPConnectionError.acpError(method)
        }
    }

    func close() {}
}
