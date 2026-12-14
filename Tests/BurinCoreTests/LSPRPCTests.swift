import XCTest
@testable import BurinCore
@testable import LSPClient

final class LSPRPCTests: XCTestCase {

    private struct FakeManagerState {
        var definitionLocations: [LSPLocation] = []
        var referenceLocations: [LSPLocation] = []
        var hoverResult: LSPHoverResult?
        var renameEdit: LSPWorkspaceEdit?
        var codeActionResults: [LSPCodeAction] = []
        var symbolResults: [LSPSymbolInfo] = []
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
        var renameEdit: LSPWorkspaceEdit? {
            get { state.withLock { $0.renameEdit } }
            set { state.withLock { $0.renameEdit = newValue } }
        }
        var codeActionResults: [LSPCodeAction] {
            get { state.withLock { $0.codeActionResults } }
            set { state.withLock { $0.codeActionResults = newValue } }
        }
        var symbolResults: [LSPSymbolInfo] {
            get { state.withLock { $0.symbolResults } }
            set { state.withLock { $0.symbolResults = newValue } }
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

        func rename(path: String, line: Int, character: Int, newName: String) async -> LSPWorkspaceEdit? {
            renameEdit
        }

        func codeActions(path: String, range: LSPRange, diagnostics: [LSPDiagnostic]) async -> [LSPCodeAction] {
            codeActionResults
        }

        func workspaceSymbols(query: String) async -> [LSPSymbolInfo] {
            symbolResults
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

    func testWorkspaceSymbolsUseHostShape() async {
        let manager = FakeManager()
        manager.symbolResults = [
            LSPSymbolInfo(
                name: "Widget",
                kind: 5,
                location: LSPLocation(
                    uri: "file:///tmp/project/src/widget.ts",
                    range: LSPRange(
                        start: LSPPosition(line: 3, character: 2),
                        end: LSPPosition(line: 3, character: 8)
                    )
                )
            )
        ]

        let result = await LSPRPC.handle(
            op: "workspace_symbol",
            args: ["query": .string("Widget")],
            projectRoot: "/tmp/project",
            manager: manager
        )

        XCTAssertEqual(result.objectValue?["success"]?.boolValue, true)
        let first = result.objectValue?["symbols"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(first?["name"]?.stringValue, "Widget")
        XCTAssertEqual(first?["line"]?.intValue, 4)
        XCTAssertEqual(first?["col"]?.intValue, 3)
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

    func testRenameSerializesWorkspaceEditToOneBasedRanges() async {
        let manager = FakeManager()
        manager.renameEdit = LSPWorkspaceEdit(changes: [
            "file:///tmp/project/src/widget.ts": [
                LSPTextEdit(
                    range: LSPRange(
                        start: LSPPosition(line: 1, character: 0),
                        end: LSPPosition(line: 1, character: 6)
                    ),
                    newText: "Renamed"
                )
            ]
        ])

        let result = await LSPRPC.handle(
            op: "rename",
            args: [
                "path": .string("src/widget.ts"),
                "line": .int(2),
                "col": .int(1),
                "new_name": .string("Renamed")
            ],
            projectRoot: "/tmp/project",
            manager: manager
        )

        XCTAssertEqual(result.objectValue?["success"]?.boolValue, true)
        let changes = result.objectValue?["changes"]?.objectValue
        let first = changes?["file:///tmp/project/src/widget.ts"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(first?["start_line"]?.intValue, 2)
        XCTAssertEqual(first?["start_col"]?.intValue, 1)
        XCTAssertEqual(first?["end_col"]?.intValue, 7)
        XCTAssertEqual(first?["new_text"]?.stringValue, "Renamed")
    }

    func testRenameRejectsASymbolCursorMismatchBeforeAskingTheServer() async throws {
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
        manager.renameEdit = LSPWorkspaceEdit(changes: [
            source.absoluteString: [LSPTextEdit(
                range: LSPRange(
                    start: LSPPosition(line: 0, character: 3),
                    end: LSPPosition(line: 0, character: 11)
                ),
                newText: "renamed"
            )]
        ])
        let base: [String: ACPValue] = [
            "path": .string("sample.vendor"),
            "line": .int(1),
            "new_name": .string("renamed"),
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
        let wrong = await LSPRPC.handle(
            op: "rename", args: base.merging(["col": .int(1)]) { _, new in new },
            projectRoot: root.path, manager: manager
        )
        XCTAssertEqual(wrong.objectValue?["success"]?.boolValue, false)
        XCTAssertEqual(wrong.objectValue?["position_mismatch"]?.boolValue, true)

        let correct = await LSPRPC.handle(
            op: "rename", args: base.merging(["col": .int(4)]) { _, new in new },
            projectRoot: root.path, manager: manager
        )
        XCTAssertEqual(correct.objectValue?["success"]?.boolValue, true)
    }

    func testDecodeHelpersRoundTripHostShape() {
        let locations = LSPRPC.decodeLocations(.object([
            "locations": .array([
                .object([
                    "path": .string("/tmp/project/src/widget.ts"),
                    "line": .int(4),
                    "col": .int(3)
                ])
            ])
        ]))
        XCTAssertEqual(locations.first?.filePath, "/tmp/project/src/widget.ts")
        XCTAssertEqual(locations.first?.range.start.line, 3)
        XCTAssertEqual(locations.first?.range.start.character, 2)

        let hover = LSPRPC.decodeHover(.object(["contents": .string("hello")]))
        XCTAssertEqual(hover?.contents, "hello")

        let diagnostics = LSPRPC.decodeDiagnostics(.object([
            "diagnostics": .array([
                .object([
                    "line": .int(2),
                    "severity": .int(1),
                    "message": .string("Missing import")
                ])
            ])
        ]))
        XCTAssertEqual(diagnostics.first?.range.start.line, 1)
        XCTAssertEqual(diagnostics.first?.message, "Missing import")

        let edit = LSPRPC.decodeWorkspaceEdit(.object([
            "changes": .object([
                "/tmp/project/src/widget.ts": .array([
                    .object([
                        "start_line": .int(2),
                        "start_col": .int(1),
                        "end_line": .int(2),
                        "end_col": .int(7),
                        "new_text": .string("Renamed")
                    ])
                ])
            ])
        ]))
        XCTAssertEqual(edit?.changes["file:///tmp/project/src/widget.ts"]?.first?.newText, "Renamed")

        let actions = LSPRPC.decodeCodeActions(.object([
            "actions": .array([
                .object([
                    "title": .string("Add import"),
                    "kind": .string("quickfix"),
                    "is_preferred": .bool(true)
                ])
            ])
        ]))
        XCTAssertEqual(actions.first?.title, "Add import")
        XCTAssertEqual(actions.first?.kind, "quickfix")
        XCTAssertEqual(actions.first?.isPreferred, true)
    }
}
