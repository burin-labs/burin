import Foundation
import XCTest
@testable import BurinCore

final class MCPFilesystemConfigTests: XCTestCase {
    func testMCPConfigDocumentDecodesCanonicalServersAndDefaults() throws {
        let document = try MCPConfigDocument.decode(
            from: Data(
                """
                {
                  "mcpServers": {
                    "filesystem": {
                      "command": "npx",
                      "args": ["-y", "@modelcontextprotocol/server-filesystem"],
                      "env": { "TOKEN_ENV": "value" },
                      "eagerSchemas": true
                    },
                    "docs": {
                      "transport": "streamable-http",
                      "url": "https://example.com/mcp",
                      "clientSecret": "legacy-plaintext",
                      "auth": {
                        "mode": "byo",
                        "client_id": "docs-client",
                        "client_secret_id": "mcp/docs-client-secret",
                        "scope": "read write"
                      },
                      "protocol_mode": "rc",
                      "protocol_version": "DRAFT-2026-v1"
                    }
                  },
                  "items": [
                    { "server": "docs", "kind": "tool", "name": "search", "enabled": false }
                  ]
                }
                """.utf8
            )
        )

        XCTAssertEqual(document.schemaVersion, MCPConfigDocument.currentSchemaVersion)
        XCTAssertTrue(document.defaultEnabled)
        XCTAssertEqual(document.servers["filesystem"]?.command, "npx")
        XCTAssertEqual(document.servers["filesystem"]?.args, ["-y", "@modelcontextprotocol/server-filesystem"])
        XCTAssertEqual(document.servers["filesystem"]?.env, ["TOKEN_ENV": "value"])
        XCTAssertTrue(document.servers["filesystem"]?.eagerSchemas ?? false)
        XCTAssertTrue(document.servers["docs"]?.isHTTPTransport ?? false)
        XCTAssertEqual(document.servers["docs"]?.clientId, "docs-client")
        XCTAssertEqual(document.servers["docs"]?.clientSecret, "legacy-plaintext")
        XCTAssertEqual(document.servers["docs"]?.clientSecretID, "mcp/docs-client-secret")
        XCTAssertEqual(document.servers["docs"]?.scopes, "read write")
        XCTAssertEqual(document.servers["docs"]?.protocolMode, "rc")
        XCTAssertEqual(document.servers["docs"]?.protocolVersion, "DRAFT-2026-v1")
        XCTAssertEqual(document.items.first?.kind, .tool)
    }

    func testMCPConfigDocumentDoesNotReadLegacyServersKey() throws {
        let document = try MCPConfigDocument.decode(
            from: Data(
                """
                {
                  "servers": {
                    "legacy": { "command": "node", "args": ["server.js"] }
                  }
                }
                """.utf8
            )
        )

        XCTAssertTrue(document.servers.isEmpty)
    }

    func testAgentPipelineProjectsMCPServersInStableNameOrder() throws {
        let projectRoot = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }
        let configDirectory = URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".burin", isDirectory: true)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        try Data(
            """
            {
              "mcpServers": {
                "order-test-zulu": { "command": "zulu" },
                "order-test-alpha": { "command": "alpha" },
                "order-test-hotel": { "command": "hotel" },
                "order-test-bravo": { "command": "bravo" },
                "order-test-yankee": { "command": "yankee" },
                "order-test-charlie": { "command": "charlie" }
              }
            }
            """.utf8
        ).write(to: configDirectory.appendingPathComponent("mcp.json"))

        let projected = AgentPipelineRunner.loadMCPConfig(
            projectRoot: projectRoot,
            workspaceTrust: .trusted
        )
        let names = try XCTUnwrap(projected.asList).compactMap { value -> String? in
            guard let name = value.asDict?["name"]?.asString,
                  name.hasPrefix("order-test-") else { return nil }
            return name
        }

        XCTAssertEqual(
            names,
            [
                "order-test-alpha",
                "order-test-bravo",
                "order-test-charlie",
                "order-test-hotel",
                "order-test-yankee",
                "order-test-zulu"
            ]
        )
    }

    func testAppendsProjectRootWhenFilesystemServerHasNoRoot() throws {
        let projectRoot = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        XCTAssertEqual(
            MCPFilesystemConfig.normalizedArguments(
                ["-y", "@modelcontextprotocol/server-filesystem"],
                projectRoot: projectRoot
            ),
            ["-y", "@modelcontextprotocol/server-filesystem", projectRoot]
        )
    }

    func testReplacesMissingFilesystemRootWithProjectRoot() throws {
        let projectRoot = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        XCTAssertEqual(
            MCPFilesystemConfig.normalizedArguments(
                ["-y", "@modelcontextprotocol/server-filesystem", "/tmp/burin-mcp-test"],
                projectRoot: projectRoot
            ),
            ["-y", "@modelcontextprotocol/server-filesystem", projectRoot]
        )
    }

    func testPreservesExistingFilesystemRoots() throws {
        let projectRoot = try makeTemporaryDirectory()
        let allowedRoot = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(atPath: projectRoot)
            try? FileManager.default.removeItem(atPath: allowedRoot)
        }

        XCTAssertEqual(
            MCPFilesystemConfig.normalizedArguments(
                ["-y", "@modelcontextprotocol/server-filesystem", allowedRoot],
                projectRoot: projectRoot
            ),
            ["-y", "@modelcontextprotocol/server-filesystem", allowedRoot]
        )
    }

    private func makeTemporaryDirectory() throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-mcp-config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }
}
