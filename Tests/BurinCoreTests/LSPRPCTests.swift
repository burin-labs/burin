import XCTest
@testable import BurinCore
@testable import LSPClient

final class LSPRPCTests: XCTestCase {

    private struct FakeManagerState {
        var definitionLocations: [LSPLocation] = []
        var referenceLocations: [LSPLocation] = []
        var hoverResult: LSPHoverResult?
        var diagnosticsByPath: [String: [LSPDiagnostic]] = [:]
        var lastDiagnosticsPath: String?
        var serverExtensions: Set<String> = []
    }

    private final class FakeManager: LSPRPCManaging {
        private let state = MutexBox(initialState: FakeManagerState())

        var definitionLocations: [LSPLocation] {
            get { state.withLock { $0.definitionLocations } }
            set { state.withLock { $0.definitionLocations = newValue } }
        }
        var referenceLocations: [LSPLocation] {
            get { state.withLock { $0.referenceLocations } }
            set { state.withLock { $0.referenceLocations = newValue } }
        }
        var hoverResult: LSPHoverResult? {
            get { state.withLock { $0.hoverResult } }
            set { state.withLock { $0.hoverResult = newValue } }
        }
        var diagnosticsByPath: [String: [LSPDiagnostic]] {
            get { state.withLock { $0.diagnosticsByPath } }
            set { state.withLock { $0.diagnosticsByPath = newValue } }
        }
        var lastDiagnosticsPath: String? {
            get { state.withLock { $0.lastDiagnosticsPath } }
            set { state.withLock { $0.lastDiagnosticsPath = newValue } }
        }
        var serverExtensions: Set<String> {
            get { state.withLock { $0.serverExtensions } }
            set { state.withLock { $0.serverExtensions = newValue } }
        }

        func openDocument(path: String, content: String) async {}

        func updateDocument(path: String, content: String, version: Int) async {}

        func gotoDefinition(path: String, line: Int, character: Int) async -> [LSPLocation] {
            definitionLocations
        }

        func findReferences(path: String, line: Int, character: Int) async -> [LSPLocation] {
            referenceLocations
        }

        func referenceQuery(path: String, line: Int, character: Int) async -> LSPReferenceQuery {
            LSPReferenceQuery(
                success: hasServer(forExtension: (path as NSString).pathExtension.lowercased()),
                locations: referenceLocations
            )
        }

        func hover(path: String, line: Int, character: Int) async -> LSPHoverResult? {
            hoverResult
        }

        func diagnostics(path: String) async {
            lastDiagnosticsPath = path
        }

        func diagnosticsForFile(path: String) -> [LSPDiagnostic] {
            diagnosticsByPath[path] ?? []
        }

        func hasServer(forExtension ext: String) -> Bool {
            serverExtensions.contains(ext.lowercased())
        }

        func hasServer(forPath path: String) -> Bool {
            hasServer(forExtension: (path as NSString).pathExtension.lowercased())
        }
    }

    func testReferenceZeroIsDistinctFromUnavailableServer() async {
        let manager = FakeManager()
        let args: [String: ACPValue] = [
            "path": .string("src/widget.vendor"), "line": .int(1), "col": .int(1)
        ]
        manager.serverExtensions = ["vendor"]
        let empty = await LSPRPC.handle(
            op: "references", args: args, projectRoot: "/tmp/project", manager: manager
        )
        XCTAssertEqual(empty.objectValue?["success"]?.boolValue, true)
        XCTAssertEqual(empty.objectValue?["locations"]?.arrayValue?.count, 0)

        manager.serverExtensions = []
        let unavailable = await LSPRPC.handle(
            op: "references", args: args, projectRoot: "/tmp/project", manager: manager
        )
        XCTAssertEqual(unavailable.objectValue?["success"]?.boolValue, false)
        XCTAssertEqual(unavailable.objectValue?["locations"]?.arrayValue?.count, 0)
    }

    func testDiagnosticsUseCachedManagerResults() async {
        let manager = FakeManager()
        manager.diagnosticsByPath["/tmp/project/src/app.ts"] = [
            LSPDiagnostic(
                range: LSPRange(
                    start: LSPPosition(line: 1, character: 0),
                    end: LSPPosition(line: 1, character: 0)
                ),
                severity: 1,
                message: "Missing import",
                source: "tsserver"
            )
        ]

        let result = await LSPRPC.handle(
            op: "diagnostics",
            args: ["path": .string("src/app.ts")],
            projectRoot: "/tmp/project",
            manager: manager
        )

        XCTAssertEqual(manager.lastDiagnosticsPath, "/tmp/project/src/app.ts")
        XCTAssertEqual(result.objectValue?["error_count"]?.intValue, 1)
        let first = result.objectValue?["diagnostics"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(first?["line"]?.intValue, 2)
        XCTAssertEqual(first?["severity_label"]?.stringValue, "ERROR")
    }

    func testReferencesRejectASymbolCursorMismatchBeforeAskingTheServer() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-lsp-position-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("sample.vendor")
        try "😀 old_name = 1; old_name_suffix = 2\n"
            .write(to: source, atomically: true, encoding: .utf8)
        XCTAssertTrue(LSPSourcePosition.names("old_name", in: "😀 old_name", line: 0, character: 3))
        XCTAssertFalse(LSPSourcePosition.names("old_name", in: "😀 old_name_suffix", line: 0, character: 5))

        let manager = FakeManager()
        let base: [String: ACPValue] = [
            "path": .string("sample.vendor"),
            "line": .int(1),
            "expected_symbol": .string("old_name")
        ]
        manager.serverExtensions = ["vendor"]
        let wrongReference = await LSPRPC.handle(
            op: "references", args: base.merging(["col": .int(1)]) { _, new in new },
            projectRoot: root.path, manager: manager
        )
        XCTAssertEqual(wrongReference.objectValue?["success"]?.boolValue, false)
        XCTAssertEqual(wrongReference.objectValue?["position_mismatch"]?.boolValue, true)
        let correctReference = await LSPRPC.handle(
            op: "references", args: base.merging(["col": .int(4)]) { _, new in new },
            projectRoot: root.path, manager: manager
        )
        XCTAssertEqual(correctReference.objectValue?["success"]?.boolValue, true)
    }
}
