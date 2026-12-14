import XCTest
@testable import BurinApp

final class MCPServerEditorDraftTests: XCTestCase {
    func testInitialDraftHydratesArgumentsAndEnvironmentPairs() {
        let config = MCPServerConfig(
            name: "Local MCP",
            displayName: "Local MCP",
            command: "node",
            arguments: ["server.js", "--stdio"],
            environmentVariables: ["TOKEN": "abc", "MODE": "debug"]
        )

        let draft = MCPServerEditorDraft(config: config)

        XCTAssertEqual(draft.argsText, "server.js\n--stdio")
        XCTAssertEqual(Set(draft.envPairs.map(\.key)), ["TOKEN", "MODE"])
        XCTAssertEqual(draft.inferredTransport, .stdio)
    }

    func testInferredTransportUsesURLPresence() {
        var config = MCPServerConfig()
        config.url = " https://example.com/mcp "

        let draft = MCPServerEditorDraft(config: config)
        XCTAssertEqual(draft.inferredTransport, .http)
    }

    func testMaterializedConfigTrimsBlankArgumentsAndEnvironmentKeys() {
        var config = MCPServerConfig()
        config.name = "Server"
        var draft = MCPServerEditorDraft(config: config)
        draft.argsText = "first\n\n second \n"
        draft.envPairs = [
            MCPServerEnvironmentPair(key: " TOKEN ", value: "abc"),
            MCPServerEnvironmentPair(key: "", value: "ignored")
        ]

        let materialized = draft.materializedConfig()

        XCTAssertEqual(materialized.arguments, ["first", "second"])
        XCTAssertEqual(materialized.environmentVariables, ["TOKEN": "abc"])
    }

    func testMaterializedHTTPConfigGeneratesSecretReferenceForPendingSecret() {
        var config = MCPServerConfig()
        config.name = "Docs MCP"
        config.url = "https://docs.example/mcp"
        config.clientId = "docs-client"
        config.clientSecret = "super-secret"
        let draft = MCPServerEditorDraft(config: config)

        let materialized = draft.materializedConfig()

        XCTAssertEqual(materialized.transport, .http)
        XCTAssertEqual(materialized.clientSecretID, "mcp/docs-mcp-client-secret")
        XCTAssertEqual(materialized.clientSecret, "super-secret")
    }

    func testInitialDraftExpandsAdvancedOAuthWhenConfigured() {
        var config = MCPServerConfig()
        config.clientSecretID = "mcp/docs-client-secret"

        let draft = MCPServerEditorDraft(config: config)

        XCTAssertTrue(draft.advancedOAuthExpanded)
    }

    func testAddAndRemoveEnvironmentVariableKeepsDraftConsistent() throws {
        var draft = MCPServerEditorDraft(config: MCPServerConfig())

        draft.addEnvironmentVariable()
        XCTAssertEqual(draft.envPairs.count, 1)
        let id = try XCTUnwrap(draft.envPairs.first?.id)

        draft.removeEnvironmentVariable(id: id)
        XCTAssertTrue(draft.envPairs.isEmpty)
    }

    func testApplyDiscoveryFillsBlankHTTPServerFields() {
        var draft = MCPServerEditorDraft(config: MCPServerConfig())

        draft.applyDiscovery(
            HarnMCPDiscoveryDescriptor(
                name: "Docs",
                description: "Docs MCP server",
                icon: nil,
                endpoint: "https://docs.example/mcp"
            )
        )

        XCTAssertEqual(draft.config.name, "Docs")
        XCTAssertEqual(draft.config.displayName, "Docs")
        XCTAssertEqual(draft.config.url, "https://docs.example/mcp")
        XCTAssertEqual(draft.inferredTransport, .http)
    }

    func testApplyDiscoveryDoesNotOverwriteExistingName() {
        var config = MCPServerConfig()
        config.name = "internal"
        config.displayName = "Internal MCP"
        config.url = "https://old.example/mcp"
        var draft = MCPServerEditorDraft(config: config)

        draft.applyDiscovery(
            HarnMCPDiscoveryDescriptor(
                name: "Public Name",
                description: "Public MCP server",
                icon: nil,
                endpoint: "https://new.example/mcp"
            )
        )

        XCTAssertEqual(draft.config.name, "internal")
        XCTAssertEqual(draft.config.displayName, "Internal MCP")
        XCTAssertEqual(draft.config.url, "https://new.example/mcp")
    }
}
