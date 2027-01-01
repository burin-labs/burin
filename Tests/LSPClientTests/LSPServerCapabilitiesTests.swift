import LanguageServerProtocol
import XCTest
@testable import LSPClient

final class LSPServerCapabilitiesTests: XCTestCase {
    private func mockCapabilities() throws -> ServerCapabilities {
        let json: [String: Any] = [
            "hoverProvider": true,
            "definitionProvider": true,
            "referencesProvider": true,
            "renameProvider": ["prepareProvider": true],
            "completionProvider": ["triggerCharacters": ["."]],
            "documentSymbolProvider": true,
            "codeActionProvider": ["codeActionKinds": ["quickfix", "refactor"]],
            "executeCommandProvider": ["commands": ["harn.applyRepair", "harn.organizeImports"]],
            "textDocumentSync": 2
        ]
        return try JSONDecoder().decode(
            ServerCapabilities.self,
            from: JSONSerialization.data(withJSONObject: json)
        )
    }

    func testUsesTypedSwiftToolchainCapabilities() throws {
        let capabilities = LSPServerCapabilities(try mockCapabilities())
        XCTAssertTrue(capabilities.supports(.hover))
        XCTAssertTrue(capabilities.supports(.definition))
        XCTAssertTrue(capabilities.supports(.references))
        XCTAssertTrue(capabilities.supports(.rename))
        XCTAssertTrue(capabilities.supports(.completion))
        XCTAssertTrue(capabilities.supports(.documentSymbol))
        XCTAssertTrue(capabilities.supports(.codeAction))
        XCTAssertTrue(capabilities.supports(.executeCommand))
        XCTAssertFalse(capabilities.supports(.signatureHelp))
        XCTAssertFalse(capabilities.supports(.workspaceSymbol))
        XCTAssertTrue(capabilities.takesEdits)
    }

    func testExecuteCommandNamesRetained() throws {
        let capabilities = LSPServerCapabilities(try mockCapabilities())
        XCTAssertTrue(capabilities.supportsCommand(LSPCommand.applyRepair))
        XCTAssertTrue(capabilities.supportsCommand("harn.organizeImports"))
        XCTAssertFalse(capabilities.supportsCommand("harn.nonexistent"))
    }

    func testFreshClientReportsNoCapabilities() async {
        let config = LanguageServerConfig(
            languageId: "cap-test",
            executablePath: "/usr/bin/false",
            arguments: [],
            fileExtensions: ["cap-test"],
            requestTimeout: 0.5
        )
        let client = LanguageServerClient(config: config)
        let capabilities = await client.capabilities
        XCTAssertEqual(capabilities, .none)
        let hover = await client.supports(.hover)
        XCTAssertFalse(hover)
    }
}
