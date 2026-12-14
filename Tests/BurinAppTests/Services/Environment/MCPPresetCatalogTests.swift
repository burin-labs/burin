import BurinCore
import XCTest
@testable import BurinApp

/// Verifies the IDE decodes Harn's canonical `harn mcp presets --json`
/// envelope (harn-vm's `mcp_presets.toml`) and maps HTTP presets into the
/// one-click `PreconfiguredMCPServer` shape the Settings UI renders.
/// Burin has no hardcoded fallback list of its own — see
/// `MCPConfigStore.loadPreconfiguredServers()`.
final class MCPPresetCatalogTests: XCTestCase {
    private let sampleEnvelope = """
    {
      "schemaVersion": 1,
      "ok": true,
      "data": {
        "schemaVersion": 1,
        "presets": [
          {
            "id": "linear",
            "name": "Linear",
            "description": "Issues, projects, and comments",
            "icon": "doc.text.fill",
            "category": "productivity",
            "transport": "http",
            "command": "",
            "args": [],
            "url": "https://mcp.linear.com/mcp",
            "authKind": "oauth",
            "oauthScopes": "read write"
          },
          {
            "id": "local-filesystem",
            "name": "Filesystem",
            "description": "Local filesystem access",
            "icon": "folder.fill",
            "category": "developer",
            "transport": "stdio",
            "command": "npx",
            "args": ["-y", "@modelcontextprotocol/server-filesystem"],
            "url": "",
            "authKind": "none"
          }
        ]
      }
    }
    """

    func testDecodesEnvelopeAndMapsOnlyHTTPPresetsToPreconfiguredServers() throws {
        let payload = try HarnJsonEnvelopeDecoder.decode(HarnMCPPresetsPayload.self, from: sampleEnvelope)
        let servers = payload.presets.compactMap(PreconfiguredMCPServer.init(preset:))

        // The stdio "local-filesystem" preset has no one-click OAuth shape.
        XCTAssertEqual(servers.count, 1)

        let linear = try XCTUnwrap(servers.first)
        XCTAssertEqual(linear.id, "linear")
        XCTAssertEqual(linear.name, "Linear")
        XCTAssertEqual(linear.url, "https://mcp.linear.com/mcp")
        XCTAssertEqual(linear.description, "Issues, projects, and comments")
        XCTAssertEqual(linear.icon, "doc.text.fill")
        XCTAssertEqual(linear.scopes, "read write")
        XCTAssertNil(linear.clientId)
    }

    func testMissingOAuthScopesDecodesToNilScopes() throws {
        let envelope = """
        {
          "schemaVersion": 1,
          "ok": true,
          "data": {
            "schemaVersion": 1,
            "presets": [
              {
                "id": "example",
                "name": "Example",
                "description": "An example server",
                "icon": "bolt.fill",
                "category": "productivity",
                "transport": "http",
                "command": "",
                "args": [],
                "url": "https://mcp.example.com/mcp",
                "authKind": "none"
              }
            ]
          }
        }
        """

        let payload = try HarnJsonEnvelopeDecoder.decode(HarnMCPPresetsPayload.self, from: envelope)
        let servers = payload.presets.compactMap(PreconfiguredMCPServer.init(preset:))

        let example = try XCTUnwrap(servers.first)
        XCTAssertNil(example.scopes)
    }
}
