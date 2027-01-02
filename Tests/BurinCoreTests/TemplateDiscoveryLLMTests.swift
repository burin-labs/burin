import XCTest
@testable import BurinCore

final class TemplateDiscoveryLLMTests: XCTestCase {

    func testParseTemplatesFromJSONLinesWithCodeFences() {
        let discovery = makeDiscovery()
        let output = """
        ```json
        {"id":"unit-test","label":"Unit Test","description":"Basic test file","category":"unit-test","scope":"file","content":"func test_{name}() {\\n    {body}\\n}"}
        {"id":"snippet","label":"Assertion","description":"Assertion helper","category":"snippet","scope":"snippet","content":"XCTAssertEqual({lhs}, {rhs})"}
        ```
        """

        let templates = discovery.parseTemplatesFromLLMOutput(output, language: "swift")

        XCTAssertEqual(templates.count, 2)
        XCTAssertEqual(templates[0].0.id, "swift-unit-test")
        XCTAssertEqual(templates[0].0.scope, .file)
        XCTAssertEqual(templates[1].0.id, "swift-snippet")
        XCTAssertEqual(templates[1].0.scope, .snippet)
    }

    func testParseTemplatesSkipsInvalidOrEmptyEntries() {
        let discovery = makeDiscovery()
        let output = """
        {"id":"valid","label":"Valid","description":"desc","category":"snippet","scope":"snippet","content":"let {name} = {value}"}
        {"id":"empty","label":"Empty","description":"desc","category":"snippet","scope":"snippet","content":""}
        not json
        """

        let templates = discovery.parseTemplatesFromLLMOutput(output, language: "swift")

        XCTAssertEqual(templates.count, 1)
        XCTAssertEqual(templates[0].0.id, "swift-valid")
    }

    func testExtractPlaceholdersReturnsSortedUniqueValues() {
        let discovery = makeDiscovery()
        let placeholders = discovery.extractPlaceholders(from: """
        func {name}() {
            let x = {value}
            print({value})
        }
        """)

        XCTAssertEqual(placeholders, ["name", "value"])
    }

    func testTemplateChecksWaitForTrust() throws {
        let discovery = makeDiscovery()
        let library = TemplateLibrary(projectRoot: discovery.projectRoot)
        try library.add(template: Template(
            id: "sh-script", label: "Script", description: "", category: "script",
            language: "sh", scope: .file, fileName: "sh-script.tmpl"
        ), content: "echo {name}")
        let scan = ScanResult.empty(projectRoot: discovery.projectRoot)

        discovery.validateAllTemplates(library: library, scanResult: scan)
        XCTAssertEqual(library.manifest.templates.map(\.compilable), [false])

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: discovery.projectRoot)
        discovery.validateAllTemplates(library: library, scanResult: scan)
        XCTAssertEqual(library.manifest.templates.map(\.compilable), [true])
    }

    private func makeDiscovery() -> TemplateDiscovery {
        let projectRoot = NSTemporaryDirectory() + "template-discovery-llm-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        return TemplateDiscovery(projectRoot: projectRoot)
    }
}
