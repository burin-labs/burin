import XCTest
@testable import BurinApp

@MainActor
final class EditorStateProviderTests: XCTestCase {

    func testInitialCursorPosition() {
        let provider = EditorStateProvider.shared
        // Default cursor should be at 1,1
        XCTAssertGreaterThanOrEqual(provider.cursorLine, 1)
        XCTAssertGreaterThanOrEqual(provider.cursorColumn, 1)
    }

    // MARK: - visibleFileContext

    func testVisibleFileContextReturnsNilWhenNoFile() {
        let provider = EditorStateProvider.shared
        let originalPath = provider.activeFilePath
        provider.activeFilePath = nil

        XCTAssertNil(provider.visibleFileContext())

        provider.activeFilePath = originalPath
    }

    func testVisibleFileContextReturnsNilWhenFileMissing() {
        let provider = EditorStateProvider.shared
        let originalPath = provider.activeFilePath

        provider.activeFilePath = "/tmp/definitely-missing-\(UUID().uuidString).swift"
        XCTAssertNil(provider.visibleFileContext())

        provider.activeFilePath = originalPath
    }

    func testVisibleFileContextReturnsFormattedContentWithLineNumbers() throws {
        let provider = EditorStateProvider.shared
        let originalPath = provider.activeFilePath
        let originalRoot = provider.projectRoot
        let originalRange = provider.visibleLineRange

        // Create a temporary file
        let tempDir = NSTemporaryDirectory()
        let tempFile = (tempDir as NSString).appendingPathComponent("test_editor_state.swift")
        let content = (1...20).map { "line \($0)" }.joined(separator: "\n")
        try content.write(toFile: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(atPath: tempFile)
            provider.activeFilePath = originalPath
            provider.projectRoot = originalRoot
            provider.visibleLineRange = originalRange
        }

        provider.activeFilePath = tempFile
        provider.projectRoot = tempDir
        provider.visibleLineRange = 1...5

        let context = provider.visibleFileContext()
        XCTAssertNotNil(context)

        // Should contain line numbers (format: "   1 | line 1")
        XCTAssertTrue(context!.contains("| line 1"))
        XCTAssertTrue(context!.contains("| line 5"))

        // Should be wrapped in code fences
        XCTAssertTrue(context!.contains("```"))

        // Should mention the file name (could be full path or just filename)
        XCTAssertTrue(
            context!.contains("test_editor_state.swift"),
            "Context should contain filename. Got: \(context!.prefix(200))"
        )
    }

    // MARK: - Selected Text Tracking

    func testSelectedTextTracking() {
        let provider = EditorStateProvider.shared
        let originalSelected = provider.selectedText
        let originalSelections = provider.selections

        provider.selectedText = "func doSomething()"
        provider.selections = [
            EditorSelection(location: 0, length: 18),
            EditorSelection(location: 42)
        ]
        XCTAssertEqual(provider.selectedText, "func doSomething()")
        XCTAssertEqual(provider.primarySelection, EditorSelection(location: 0, length: 18))

        provider.selectedText = ""
        provider.selections = [EditorSelection(location: 0)]
        XCTAssertEqual(provider.selectedText, "")

        provider.selectedText = originalSelected
        provider.selections = originalSelections
    }

    // MARK: - Snapshot

    func testSnapshotReturnsCorrectStructure() {
        let provider = EditorStateProvider.shared
        let originalPath = provider.activeFilePath
        let originalTabs = provider.openTabPaths
        let originalUnsaved = provider.unsavedPaths
        let originalCursorLine = provider.cursorLine
        let originalCursorCol = provider.cursorColumn

        provider.activeFilePath = "/tmp/test.swift"
        provider.openTabPaths = ["/tmp/test.swift", "/tmp/other.ts"]
        provider.unsavedPaths = ["/tmp/test.swift"]
        provider.cursorLine = 42
        provider.cursorColumn = 10

        let snapshot = provider.snapshot()

        XCTAssertEqual(snapshot.activeFile, "/tmp/test.swift")
        XCTAssertEqual(snapshot.openTabs.count, 2)
        XCTAssertEqual(snapshot.cursorLine, 42)
        XCTAssertEqual(snapshot.cursorColumn, 10)
        XCTAssertEqual(snapshot.unsavedFileCount, 1)

        // Check tab info
        let testTab = snapshot.openTabs.first { $0.path == "/tmp/test.swift" }
        XCTAssertNotNil(testTab)
        XCTAssertEqual(testTab?.fileName, "test.swift")
        XCTAssertTrue(testTab?.isUnsaved ?? false)

        let otherTab = snapshot.openTabs.first { $0.path == "/tmp/other.ts" }
        XCTAssertNotNil(otherTab)
        XCTAssertFalse(otherTab?.isUnsaved ?? true)

        // Restore
        provider.activeFilePath = originalPath
        provider.openTabPaths = originalTabs
        provider.unsavedPaths = originalUnsaved
        provider.cursorLine = originalCursorLine
        provider.cursorColumn = originalCursorCol
    }

    func testSnapshotAsTextContainsActiveFile() {
        let provider = EditorStateProvider.shared
        let originalPath = provider.activeFilePath
        let originalTabs = provider.openTabPaths

        provider.activeFilePath = "/tmp/snapshot_test.swift"
        provider.openTabPaths = ["/tmp/snapshot_test.swift"]

        let snapshot = provider.snapshot()
        let text = snapshot.asText()

        XCTAssertTrue(text.contains("Editor state"))
        XCTAssertTrue(text.contains("/tmp/snapshot_test.swift"))
        XCTAssertTrue(text.contains("Open tabs (1)"))

        provider.activeFilePath = originalPath
        provider.openTabPaths = originalTabs
    }

    func testSnapshotAsTextNoFileOpen() {
        let provider = EditorStateProvider.shared
        let originalPath = provider.activeFilePath

        provider.activeFilePath = nil

        let snapshot = provider.snapshot()
        let text = snapshot.asText()

        XCTAssertTrue(text.contains("No file open"))

        provider.activeFilePath = originalPath
    }
}
