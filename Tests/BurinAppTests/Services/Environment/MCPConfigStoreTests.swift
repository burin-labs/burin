import BurinCore
import XCTest
@testable import BurinApp

@MainActor
final class MCPConfigStoreTests: XCTestCase {
    private var directory: URL!
    private var store: MCPConfigStore!
    private var trust: WorkspaceTrustStore!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCPConfigStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        trust = WorkspaceTrustStore(filePath: directory.appendingPathComponent("trust.json").path)
        store = MCPConfigStore(configDirectory: directory, trustStore: trust)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        store = nil
        directory = nil
        try await super.tearDown()
    }

    func testSystemClientSecretStoreIsInertUnderXCTest() throws {
        XCTAssertTrue(SystemCredentialAccessPolicy.isDisabled())
        let systemStore = HarnMCPClientSecretStore()

        XCTAssertNil(try systemStore.clientSecret(
            secretID: "mcp/prompt-canary",
            projectRoot: directory.path
        ))
        XCTAssertThrowsError(try systemStore.setClientSecret(
            "must-not-reach-keychain",
            secretID: "mcp/prompt-canary",
            projectRoot: directory.path
        ))
    }

    func testSaveAndLoadConfigsRoundTripThroughMCPJSON() throws {
        var server = MCPServerConfig()
        server.name = "filesystem"
        server.displayName = "filesystem"
        server.transport = .stdio
        server.command = "npx"
        server.arguments = ["-y", "@modelcontextprotocol/server-filesystem"]

        store.saveUserServer(server, projectRoot: "")

        let reloaded = MCPConfigStore(configDirectory: directory)
        let reloadedServer = try XCTUnwrap(reloaded.servers.first)
        XCTAssertEqual(reloaded.servers.count, 1)
        XCTAssertEqual(reloadedServer.name, server.name)
        XCTAssertEqual(reloadedServer.displayName, server.displayName)
        XCTAssertEqual(reloadedServer.transport, server.transport)
        XCTAssertEqual(reloadedServer.command, server.command)
        XCTAssertEqual(reloadedServer.arguments, server.arguments)

        let object = try loadConfigObject()
        let mcpServers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
        let filesystem = try XCTUnwrap(mcpServers["filesystem"] as? [String: Any])
        XCTAssertEqual(filesystem["command"] as? String, "npx")
        XCTAssertEqual(filesystem["args"] as? [String], ["-y", "@modelcontextprotocol/server-filesystem"])
    }

    func testASavedServerReplacesTheOneOfThatName() throws {
        var first = MCPServerConfig()
        first.name = "linear"
        first.transport = .http
        first.url = "https://mcp.linear.app/mcp"
        store.saveUserServer(first, projectRoot: "")

        var second = first
        second.url = "https://elsewhere.example/mcp"
        store.saveUserServer(second, projectRoot: "")

        XCTAssertEqual(store.servers.map(\.url), ["https://elsewhere.example/mcp"])
    }

    func testLoadFromProjectConfigFileImportsTrustedOverlayServers() throws {
        let projectRoot = try makeProject()
        try """
        {
          "mcpServers": {
            "localfs": {
              "command": "npx",
              "args": ["-y", "@modelcontextprotocol/server-filesystem"]
            },
            "notes": {
              "transport": "http",
              "url": "https://example.com/mcp",
              "clientId": "test-client",
              "scopes": "read write",
              "protocolMode": "rc"
            }
          }
        }
        """.write(
            to: URL(fileURLWithPath: projectRoot).appendingPathComponent(".burin/mcp.json"),
            atomically: true,
            encoding: .utf8
        )

        trust.setTrustLevel(.trusted, forProjectRoot: projectRoot)
        store.showServers(of: projectRoot)

        XCTAssertTrue(store.servers.contains { $0.name == "localfs" && $0.transport == .stdio && $0.command == "npx" })
        XCTAssertTrue(store.servers.contains { $0.name == "localfs" && $0.arguments.contains(projectRoot) })
        XCTAssertTrue(store.servers.contains { $0.name == "notes" && $0.transport == .http && $0.url == "https://example.com/mcp" })
        XCTAssertTrue(store.servers.contains { $0.name == "notes" && $0.protocolMode == .rc })
    }

    func testLoadHTTPServerReadsNestedOAuthAuthReference() throws {
        try """
        {
          "mcpServers": {
            "docs": {
              "transport": "http",
              "url": "https://docs.example/mcp",
              "clientSecret": "legacy-plaintext-must-not-load",
              "auth": {
                "mode": "byo",
                "client_id": "docs-client",
                "client_secret_id": "mcp/docs-client-secret",
                "scopes": "read:docs write:docs"
              }
            }
          }
        }
        """.write(to: directory.appendingPathComponent("mcp.json"), atomically: true, encoding: .utf8)

        store.loadConfigs()

        let docs = try XCTUnwrap(store.servers.first { $0.name == "docs" })
        XCTAssertEqual(docs.transport, .http)
        XCTAssertEqual(docs.url, "https://docs.example/mcp")
        XCTAssertEqual(docs.clientId, "docs-client")
        XCTAssertEqual(docs.clientSecretID, "mcp/docs-client-secret")
        XCTAssertEqual(docs.oauthScopes, "read:docs write:docs")
        XCTAssertEqual(docs.clientSecret, "")
    }

    func testLoadConfigsProjectsServersInStableNameOrder() throws {
        try """
        {
          "mcpServers": {
            "zulu": { "command": "zulu" },
            "alpha": { "command": "alpha" },
            "hotel": { "command": "hotel" },
            "bravo": { "command": "bravo" },
            "yankee": { "command": "yankee" },
            "charlie": { "command": "charlie" }
          }
        }
        """.write(to: directory.appendingPathComponent("mcp.json"), atomically: true, encoding: .utf8)

        store.loadConfigs()

        XCTAssertEqual(
            store.servers.map(\.name),
            ["alpha", "bravo", "charlie", "hotel", "yankee", "zulu"]
        )
    }

    func testSaveHTTPServerWritesAuthReferenceAndStoresPendingSecret() throws {
        let secretStore = InMemoryMCPClientSecretStore()
        store = MCPConfigStore(configDirectory: directory, clientSecretStore: secretStore, trustStore: trust)
        let projectRoot = try makeProject()
        trust.setTrustLevel(.trusted, forProjectRoot: projectRoot)
        store.showServers(of: projectRoot)

        var server = MCPServerConfig()
        server.name = "docs"
        server.displayName = "Docs"
        server.transport = .http
        server.url = "https://docs.example/mcp"
        server.clientId = "docs-client"
        server.clientSecret = "super-secret"
        server.oauthScopes = "read:docs"

        store.saveUserServer(server, projectRoot: projectRoot)

        let object = try loadConfigObject()
        let mcpServers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
        let docs = try XCTUnwrap(mcpServers["docs"] as? [String: Any])
        let auth = try XCTUnwrap(docs["auth"] as? [String: Any])
        XCTAssertEqual(docs["transport"] as? String, "http")
        XCTAssertEqual(docs["url"] as? String, "https://docs.example/mcp")
        XCTAssertEqual(auth["mode"] as? String, "byo")
        XCTAssertEqual(auth["client_id"] as? String, "docs-client")
        XCTAssertEqual(auth["client_secret_id"] as? String, "mcp/docs-client-secret")
        XCTAssertEqual(auth["scopes"] as? String, "read:docs")
        XCTAssertNil(docs["clientSecret"])
        let encoded = try XCTUnwrap(
            String(data: try JSONSerialization.data(withJSONObject: object), encoding: .utf8)
        )
        XCTAssertFalse(encoded.contains("super-secret"))
        XCTAssertEqual(
            try secretStore.clientSecret(secretID: "mcp/docs-client-secret", projectRoot: projectRoot),
            "super-secret"
        )
        XCTAssertEqual(store.servers.first { $0.name == "docs" }?.clientSecret, "")
        XCTAssertEqual(store.servers.first { $0.name == "docs" }?.clientSecretID, "mcp/docs-client-secret")
    }

    func testClientSecretResolvesConfiguredReference() throws {
        let secretStore = InMemoryMCPClientSecretStore()
        store = MCPConfigStore(configDirectory: directory, clientSecretStore: secretStore, trustStore: trust)
        let projectRoot = try makeProject()
        try secretStore.setClientSecret("super-secret", secretID: "mcp/docs-client-secret", projectRoot: projectRoot)

        var server = MCPServerConfig()
        server.name = "docs"
        server.transport = .http
        server.clientSecretID = "mcp/docs-client-secret"

        XCTAssertEqual(try store.clientSecret(for: server, projectRoot: projectRoot), "super-secret")
    }

    func testLoadFromProjectConfigFileRequiresWorkspaceTrust() throws {
        let projectRoot = try makeProject()
        try """
        {"mcpServers":{"localfs":{"command":"npx","args":[]}}}
        """.write(
            to: URL(fileURLWithPath: projectRoot).appendingPathComponent(".burin/mcp.json"),
            atomically: true,
            encoding: .utf8
        )

        store.showServers(of: projectRoot)

        XCTAssertTrue(store.servers.isEmpty)
    }

    func testLoadFromProjectConfigFileUsesCanonicalMCPServersKeyOnly() throws {
        let projectRoot = try makeProject()
        try """
        {
          "servers": {
            "legacy": {
              "command": "npx",
              "args": ["-y", "@modelcontextprotocol/server-filesystem"]
            }
          }
        }
        """.write(
            to: URL(fileURLWithPath: projectRoot).appendingPathComponent(".burin/mcp.json"),
            atomically: true,
            encoding: .utf8
        )

        trust.setTrustLevel(.trusted, forProjectRoot: projectRoot)
        store.showServers(of: projectRoot)

        XCTAssertTrue(store.servers.isEmpty)
    }

    func testProjectOverlayServerRuntimeUpdateDoesNotPersistToUserConfig() throws {
        try """
        {
          "mcpServers": {
            "remote": { "transport": "http", "url": "https://global.example/mcp" }
          }
        }
        """.write(to: directory.appendingPathComponent("mcp.json"), atomically: true, encoding: .utf8)
        let projectRoot = try makeProject()
        try """
        {
          "mcpServers": {
            "projectfs": {
              "command": "npx",
              "args": ["-y", "@modelcontextprotocol/server-filesystem"]
            }
          }
        }
        """.write(
            to: URL(fileURLWithPath: projectRoot).appendingPathComponent(".burin/mcp.json"),
            atomically: true,
            encoding: .utf8
        )

        trust.setTrustLevel(.trusted, forProjectRoot: projectRoot)
        store.showServers(of: projectRoot)
        var projectServer = try XCTUnwrap(store.servers.first { $0.name == "projectfs" })
        XCTAssertFalse(store.isUserConfigured(projectServer))

        projectServer.statusMessage = "runtime status only"
        store.updateShownServer(projectServer, projectRoot: projectRoot)

        let object = try loadConfigObject()
        let mcpServers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
        XCTAssertNotNil(mcpServers["remote"])
        XCTAssertNil(mcpServers["projectfs"])
        XCTAssertEqual(store.servers.first { $0.name == "projectfs" }?.statusMessage, "runtime status only")
    }

    func testCatalogRequestPassesAllowlistOverlayAndAdvertisedItems() throws {
        try """
        {
          "defaultEnabled": true,
          "items": [
            { "server": "github", "kind": "tool", "name": "create_issue", "enabled": false }
          ]
        }
        """.write(to: directory.appendingPathComponent("mcp.json"), atomically: true, encoding: .utf8)
        let projectRoot = try makeProject()
        try """
        {
          "items": [
            { "server": "linear", "kind": "prompt", "name": "summarize", "enabled": true }
          ]
        }
        """.write(
            to: URL(fileURLWithPath: projectRoot).appendingPathComponent(".burin/mcp.json"),
            atomically: true,
            encoding: .utf8
        )

        trust.setTrustLevel(.trusted, forProjectRoot: projectRoot)
        let params = try store.catalogRequestParams(projectRoot: projectRoot)
        let object = try XCTUnwrap(params.objectValue)
        XCTAssertEqual(object["allowlist"]?["defaultEnabled"]?.boolValue, true)
        XCTAssertEqual(object["overlay"]?["items"]?.arrayValue?.first?["server"]?.stringValue, "linear")
        XCTAssertEqual(object["advertised"]?["github"]?.arrayValue?.first?["name"]?.stringValue, "create_issue")
        XCTAssertEqual(object["advertised"]?["linear"]?.arrayValue?.first?["kind"]?.stringValue, "prompt")
    }

    func testSetUserItemEnabledPreservesServerConfigAndPrunesDefaultDecisions() throws {
        try """
        {
          "mcpServers": {
            "remote": { "transport": "streamable-http", "url": "https://example.com/mcp" }
          },
          "defaultEnabled": true,
          "items": [
            { "server": "github", "kind": "tool", "name": "create_issue", "enabled": false }
          ]
        }
        """.write(to: directory.appendingPathComponent("mcp.json"), atomically: true, encoding: .utf8)

        try store.setUserItemEnabled(
            MCPItemDecision(server: "github", kind: .tool, name: "create_issue", enabled: true)
        )

        let object = try loadConfigObject()
        let mcpServers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
        let remote = try XCTUnwrap(mcpServers["remote"] as? [String: Any])
        XCTAssertEqual(remote["url"] as? String, "https://example.com/mcp")
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual((object["items"] as? [[String: Any]])?.count, 0)
    }

    private func makeProject() throws -> String {
        let project = directory.appendingPathComponent("project-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: project.appendingPathComponent(".burin", isDirectory: true),
            withIntermediateDirectories: true
        )
        return project.path
    }

    private func loadConfigObject() throws -> [String: Any] {
        let data = try Data(contentsOf: directory.appendingPathComponent("mcp.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private final class InMemoryMCPClientSecretStore: MCPClientSecretStoring {
    private var values: [String: String] = [:]

    func setClientSecret(_ value: String, secretID: String, projectRoot: String) throws {
        values[key(secretID: secretID, projectRoot: projectRoot)] = value
    }

    func clientSecret(secretID: String, projectRoot: String) throws -> String? {
        values[key(secretID: secretID, projectRoot: projectRoot)]
    }

    private func key(secretID: String, projectRoot: String) -> String {
        "\(projectRoot)\u{0}\(secretID)"
    }
}
