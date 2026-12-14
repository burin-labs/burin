import LanguageServerProtocol
import XCTest
@testable import LSPClient

/// Covers the JSON → `LSPWorkspaceEdit` decode shared by `rename`,
/// `codeActions`, and `applyRepair`. The decode is the contract surface for
/// harn-lsp's `harn.applyRepair` result, so it is worth pinning directly.
final class LanguageServerClientWorkspaceEditTests: XCTestCase {

    private func makeClient() -> LanguageServerClient {
        LanguageServerClient(config: LanguageServerConfig(
            languageId: "harn",
            executablePath: "/usr/bin/false",
            arguments: [],
            fileExtensions: ["harn"]
        ))
    }

    private func payload(_ json: String) throws -> LSPAny {
        try JSONDecoder().decode(LSPAny.self, from: Data(json.utf8))
    }

    func testParseWorkspaceEditDecodesChanges() async throws {
        let client = makeClient()
        let raw = try payload("""
        {"changes":{"file:///repair.harn":[{
          "range":{"start":{"line":1,"character":2},"end":{"line":1,"character":5}},
          "newText":"let"
        }]}}
        """)

        let edit = await client.parseWorkspaceEdit(raw)
        let textEdits = try? XCTUnwrap(edit?.changes["file:///repair.harn"])
        XCTAssertEqual(textEdits?.count, 1)
        XCTAssertEqual(textEdits?.first?.newText, "let")
        XCTAssertEqual(textEdits?.first?.range.start.line, 1)
        XCTAssertEqual(textEdits?.first?.range.start.character, 2)
    }

    func testParseWorkspaceEditReturnsNilForNonEditPayloads() async {
        let client = makeClient()
        // harn-lsp returns JSON null when a `repair_id` resolves to no edit.
        let none = await client.parseWorkspaceEdit(.null)
        XCTAssertNil(none)
        let empty = await client.parseWorkspaceEdit(.dictionary(["unrelated": .int(1)]))
        XCTAssertNil(empty)
    }

    func testParseWorkspaceEditDecodesMultiFileChanges() async throws {
        let client = makeClient()
        let raw = try payload("""
        {"changes":{
          "file:///a.harn":[{
            "range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},
            "newText":"A"
          }],
          "file:///b.harn":[{
            "range":{"start":{"line":3,"character":0},"end":{"line":3,"character":2}},
            "newText":"BB"
          }]
        }}
        """)

        let edit = await client.parseWorkspaceEdit(raw)
        XCTAssertEqual(edit?.changes.count, 2)
        XCTAssertEqual(edit?.changes["file:///b.harn"]?.first?.newText, "BB")
    }
}
