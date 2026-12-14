import XCTest
@testable import BurinApp

final class EditorStateTests: XCTestCase {

    // MARK: - asText with no file open

    func testSnapshotNoFileOpen() {
        let snapshot = EditorSnapshot(
            activeFile: nil,
            openTabs: [],
            cursorLine: 1,
            cursorColumn: 1,
            visibleLines: 1...50,
            diagnosticSummary: DiagnosticSummary(errorCount: 0, warningCount: 0, fileErrors: [:]),
            activeLanguageServers: [],
            unsavedFileCount: 0
        )

        let text = snapshot.asText()
        XCTAssertTrue(text.contains("No file open"))
        XCTAssertTrue(text.contains("Open tabs (0)"))
        XCTAssertTrue(text.contains("0 errors, 0 warnings"))
        XCTAssertFalse(text.contains("Cursor:"))
    }

    // MARK: - asText with active file and tabs

    func testSnapshotWithActiveFileAndTabs() {
        let snapshot = EditorSnapshot(
            activeFile: "/project/Sources/main.swift",
            openTabs: [
                TabInfo(path: "/project/Sources/main.swift", fileName: "main.swift", isUnsaved: false),
                TabInfo(path: "/project/Sources/utils.swift", fileName: "utils.swift", isUnsaved: false)
            ],
            cursorLine: 42,
            cursorColumn: 15,
            visibleLines: 30...80,
            diagnosticSummary: DiagnosticSummary(errorCount: 0, warningCount: 0, fileErrors: [:]),
            activeLanguageServers: ["swift"],
            unsavedFileCount: 0
        )

        let text = snapshot.asText()
        XCTAssertTrue(text.contains("Active file: /project/Sources/main.swift"))
        XCTAssertTrue(text.contains("Cursor: line 42, col 15"))
        XCTAssertTrue(text.contains("Visible lines: 30-80"))
        XCTAssertTrue(text.contains("Open tabs (2)"))
        XCTAssertTrue(text.contains("main.swift *"))
        XCTAssertTrue(text.contains("utils.swift"))
        XCTAssertTrue(text.contains("Language servers: swift"))
    }

    // MARK: - Unsaved markers

    func testUnsavedMarkersAppear() {
        let snapshot = EditorSnapshot(
            activeFile: "/project/file.swift",
            openTabs: [
                TabInfo(path: "/project/file.swift", fileName: "file.swift", isUnsaved: true),
                TabInfo(path: "/project/clean.swift", fileName: "clean.swift", isUnsaved: false)
            ],
            cursorLine: 1,
            cursorColumn: 1,
            visibleLines: 1...50,
            diagnosticSummary: DiagnosticSummary(errorCount: 0, warningCount: 0, fileErrors: [:]),
            activeLanguageServers: [],
            unsavedFileCount: 1
        )

        let text = snapshot.asText()
        XCTAssertTrue(text.contains("file.swift [unsaved]"))
        XCTAssertFalse(text.contains("clean.swift [unsaved]"))
        XCTAssertTrue(text.contains("Unsaved files: 1"))
    }

    // MARK: - Diagnostic summary formatting

    func testDiagnosticSummaryFormatting() {
        let snapshot = EditorSnapshot(
            activeFile: "/project/broken.swift",
            openTabs: [
                TabInfo(path: "/project/broken.swift", fileName: "broken.swift", isUnsaved: false)
            ],
            cursorLine: 10,
            cursorColumn: 5,
            visibleLines: 1...50,
            diagnosticSummary: DiagnosticSummary(
                errorCount: 3,
                warningCount: 1,
                fileErrors: [
                    "/project/broken.swift": [
                        "12: Cannot convert value of type 'Int' to 'String'",
                        "25: Missing return in a function expected to return 'Bool'"
                    ]
                ]
            ),
            activeLanguageServers: ["swift"],
            unsavedFileCount: 0
        )

        let text = snapshot.asText()
        XCTAssertTrue(text.contains("3 errors, 1 warning"))
        XCTAssertTrue(text.contains("broken.swift:"))
        XCTAssertTrue(text.contains("12: Cannot convert value"))
        XCTAssertTrue(text.contains("25: Missing return"))
    }

    // MARK: - Cursor position display
}
