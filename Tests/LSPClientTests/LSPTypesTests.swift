import LanguageServerProtocol
import XCTest
@testable import LSPClient

final class LSPTypesTests: XCTestCase {

    // MARK: - LSPLocation

    func testLocationFilePathFromFileURI() {
        let location = LSPLocation(
            uri: "file:///Users/dev/project/src/main.swift",
            range: LSPRange(
                start: LSPPosition(line: 0, character: 0),
                end: LSPPosition(line: 0, character: 0)
            )
        )
        XCTAssertEqual(location.filePath, "/Users/dev/project/src/main.swift")
    }

    func testLocationFilePathWithPercentEncoding() {
        let location = LSPLocation(
            uri: "file:///Users/dev/my%20project/src/main.swift",
            range: LSPRange(
                start: LSPPosition(line: 0, character: 0),
                end: LSPPosition(line: 0, character: 0)
            )
        )
        XCTAssertEqual(location.filePath, "/Users/dev/my project/src/main.swift")
    }

    func testLocationFilePathFromLocalhostFileURI() {
        let location = LSPLocation(
            uri: "file://localhost/Users/dev/project/src/main.swift",
            range: LSPRange(
                start: LSPPosition(line: 0, character: 0),
                end: LSPPosition(line: 0, character: 0)
            )
        )
        XCTAssertEqual(location.filePath, "/Users/dev/project/src/main.swift")
    }

    func testFileURIEncodesReservedPathCharacters() {
        let uri = LSPFileURI.uri(forPath: "/Users/dev/my project/hash#file.swift")
        XCTAssertEqual(uri, "file:///Users/dev/my%20project/hash%23file.swift")
        XCTAssertEqual(LSPFileURI.filePath(from: uri), "/Users/dev/my project/hash#file.swift")
    }

    func testLocationFilePathNonFileURI() {
        let location = LSPLocation(
            uri: "https://example.com/file.swift",
            range: LSPRange(
                start: LSPPosition(line: 0, character: 0),
                end: LSPPosition(line: 0, character: 0)
            )
        )
        XCTAssertEqual(location.filePath, "https://example.com/file.swift")
    }

    // MARK: - Harn Diagnostic Metadata

    func testCanonicalDiagnosticRetainsHarnMetadata() {
        let wire = Diagnostic(
            range: Position(line: 3, utf16index: 0)..<Position(line: 3, utf16index: 15),
            severity: .error,
            code: nil,
            source: "harn",
            message: "cannot infer type for `x`",
            data: .dictionary([
                "code": "HARN-TYP-014",
                "repair_id": "type/infer-annotation",
                "safety": "behavior-preserving"
            ])
        )
        let parsed = LSPDiagnostic(wire)
        XCTAssertEqual(parsed.code, "HARN-TYP-014")
        XCTAssertEqual(parsed.repairId, "type/infer-annotation")
        XCTAssertEqual(parsed.safety, .behaviorPreserving)
    }

    func testHarnDiagnosticSafetyOrderingMatchesDeclaredTaxonomy() {
        // The IDE relies on `sortIndex` to list cheap fixes before
        // disruptive ones. Lock the order so unintended reshuffles get
        // caught by the test rather than at user-visible runtime.
        let ordered: [HarnDiagnosticSafety] = HarnDiagnosticSafety.allCases
            .sorted { $0.sortIndex < $1.sortIndex }
        XCTAssertEqual(
            ordered,
            [
                .formatOnly,
                .behaviorPreserving,
                .scopeLocal,
                .surfaceChanging,
                .capabilityChanging,
                .needsHuman
            ]
        )
    }

    func testHarnDiagnosticSafetyOneClickApplyOnlyForSafestClasses() {
        XCTAssertTrue(HarnDiagnosticSafety.formatOnly.supportsOneClickApply)
        XCTAssertTrue(HarnDiagnosticSafety.behaviorPreserving.supportsOneClickApply)
        XCTAssertFalse(HarnDiagnosticSafety.scopeLocal.supportsOneClickApply)
        XCTAssertFalse(HarnDiagnosticSafety.surfaceChanging.supportsOneClickApply)
        XCTAssertFalse(HarnDiagnosticSafety.capabilityChanging.supportsOneClickApply)
        XCTAssertFalse(HarnDiagnosticSafety.needsHuman.supportsOneClickApply)
    }

    func testHarnDiagnosticSafetyDestructiveFlag() {
        XCTAssertFalse(HarnDiagnosticSafety.formatOnly.isDestructive)
        XCTAssertFalse(HarnDiagnosticSafety.behaviorPreserving.isDestructive)
        XCTAssertFalse(HarnDiagnosticSafety.scopeLocal.isDestructive)
        XCTAssertTrue(HarnDiagnosticSafety.surfaceChanging.isDestructive)
        XCTAssertTrue(HarnDiagnosticSafety.capabilityChanging.isDestructive)
        XCTAssertTrue(HarnDiagnosticSafety.needsHuman.isDestructive)
    }

    // MARK: - Initialization options

    func testJSONValueUsesCanonicalNestedInitializationOptions() throws {
        let value = LSPJSONValue.dictionary([
            "harn": .dictionary([
                "rules": .dictionary([
                    "enabled": .bool(true),
                    "ruleDirs": .array([.string("rules")]),
                    "rulePacks": .array([.string("burin/core")]),
                    "placeholder": .null
                ])
            ])
        ])

        guard case .dictionary(let root) = value,
              case .dictionary(let harn) = root["harn"],
              case .dictionary(let rules) = harn["rules"] else {
            return XCTFail("expected nested dictionaries")
        }
        XCTAssertEqual(rules["enabled"], .bool(true))
        XCTAssertEqual(rules["ruleDirs"], .array([.string("rules")]))
        XCTAssertEqual(rules["rulePacks"], .array([.string("burin/core")]))
        XCTAssertEqual(rules["placeholder"], .null)
    }

    // MARK: - Framing

    func testContentLengthParserIgnoresMalformedHeaders() {
        XCTAssertNil(LSPProtocolFraming.contentLength(from: "Content-Length:\r\n"))
        XCTAssertNil(LSPProtocolFraming.contentLength(from: "Content-Length: -1\r\n"))
        XCTAssertNil(LSPProtocolFraming.contentLength(from: "Content-Type: application/vscode-jsonrpc\r\n"))
    }

    func testContentLengthParserAcceptsCaseInsensitiveHeaderName() {
        XCTAssertEqual(
            LSPProtocolFraming.contentLength(
                from: "Content-Type: application/vscode-jsonrpc\r\ncontent-length: 42\r\n"
            ),
            42
        )
    }
}
