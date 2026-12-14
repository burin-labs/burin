import Foundation
import XCTest
@testable import BurinCore
@testable import BurinApp

/// Drives `HarnMCPAuthACPClient.start` against a fake `harn serve acp` child so the
/// real Process/Pipe framing, request ids, server-request replies, error mapping and
/// exit handling are covered, not only the scripted transport.
final class HarnMCPAuthACPClientProcessTests: XCTestCase {
    private static let script = """
    #!/bin/sh
    while IFS= read -r line; do
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9]*\\).*/\\1/p')
      case "$line" in
        *authorize*)
          printf '{"jsonrpc":"2.0","id":%s,"result":{"authorizeUrl":"https://a.example/auth","state":"s1"}}\\n' "$id" ;;
        *oauth_callback*)
          printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"callback rejected"}}\\n' "$id" ;;
        *import_token*)
          printf '{"jsonrpc":"2.0","id":77,"method":"fs/read_text_file","params":{}}\\n'
          IFS= read -r reply
          case "$reply" in
            *-32601*) printf '{"jsonrpc":"2.0","id":%s,"result":{"ok":true,"expiresAt":4102444900}}\\n' "$id" ;;
            *) printf '{"jsonrpc":"2.0","id":%s,"result":{"ok":false}}\\n' "$id" ;;
          esac ;;
        *catalog*)
          printf 'Authorization: Bearer child-secret\\n' >&2
          exit 3 ;;
        *)
          printf '{"jsonrpc":"2.0","id":%s,"result":{}}\\n' "$id" ;;
      esac
    done
    """

    private func makeClient() async throws -> (HarnMCPAuthACPClient, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-auth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("fake-harn")
        try Self.script.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        let client = try await HarnMCPAuthACPClient.start(
            binaryPath: path.path,
            projectRoot: dir.path,
            environment: ["PATH": "/usr/bin:/bin"]
        )
        return (client, dir)
    }

    func testProcessClientFramesRequestsMapsErrorsAndAnswersServerRequests() async throws {
        let (client, dir) = try await makeClient()
        defer {
            client.close()
            try? FileManager.default.removeItem(at: dir)
        }

        let authorization = try await client.authorize(
            serverURL: "https://mcp.example.com/mcp", redirectURI: "burin://mcp/oauth",
            clientID: nil, clientSecret: nil, scopes: nil
        )
        XCTAssertEqual(authorization.state, "s1")
        XCTAssertEqual(authorization.authorizeURL, "https://a.example/auth")

        do {
            _ = try await client.completeOAuthCallback(redirectURL: "burin://mcp/oauth?code=x")
            XCTFail("an ACP error response must throw")
        } catch MCPConnectionError.acpError(let message) {
            XCTAssertEqual(message, "callback rejected")
        }

        // The child asks the client to read a file mid-request; the client must answer
        // methodNotFound (the child only reports ok when it sees code -32601).
        let imported = try await client.importToken(
            serverURL: "https://mcp.example.com/mcp",
            token: LegacyLocalOAuthToken(
                accessToken: "a", refreshToken: "r", expiresAt: nil,
                tokenEndpoint: "https://auth.example.com/token", clientID: "c",
                clientSecret: nil, resource: "https://mcp.example.com/mcp"
            )
        )
        XCTAssertEqual(imported.expiresAt?.timeIntervalSince1970, 4_102_444_900)

        do {
            _ = try await client.catalog(params: .object([:]))
            XCTFail("a child that exits mid-request must throw")
        } catch MCPConnectionError.processExited {
        }
    }
}
