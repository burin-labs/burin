import SwiftUI
import XCTest
@testable import BurinApp

/// The assistant's "Insert" and "Replace" act on the pane in use, never on
/// another file that happens to be visible beside it.
@MainActor
final class SplitPaneCommandTests: XCTestCase {
    private var root: URL!
    private var window: NSWindow!
    private var left: DocumentModel!
    private var right: DocumentModel!

    override func setUp() async throws {
        try open(sameFile: false)
    }

    private func open(sameFile: Bool) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("split-panes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        left = try document("left.txt")
        right = sameFile ? left : try document("right.txt")

        let split = EditorSplitState()
        split.selectFile(left.filePath)
        split.split(direction: .horizontal)
        split.selectFile(right.filePath)
        let hosting = NSHostingView(rootView: SplitEditorView(
            splitState: split,
            themeManager: .shared,
            openDocuments: Dictionary([left, right].map { ($0.filePath, $0) }, uniquingKeysWith: { first, _ in first }),
            activeFilePath: right.filePath,
            onNavigate: { _, _ in }
        ).frame(width: 900, height: 400))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400),
                          styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        settle()
        XCTAssertEqual(editors(in: hosting).count, 2, "Both panes must show an editor")
    }

    override func tearDown() async throws {
        try close()
    }

    private func close() throws {
        window.contentView = nil
        left.stopWatching()
        right.stopWatching()
        try FileManager.default.removeItem(at: root)
    }

    func testInsertAtCursorChangesOnlyTheFocusedPane() {
        NotificationCenter.default.post(name: .applyCodeInsertAtCursor, object: nil, userInfo: ["code": "NEW "])
        settle()
        XCTAssertEqual(right.content, "NEW original\n")
        XCTAssertEqual(left.content, "original\n")
    }

    /// A new split shows one file twice.
    func testInsertLandsOnceWhenBothPanesShowTheSameFile() throws {
        try close()
        try open(sameFile: true)
        NotificationCenter.default.post(name: .applyCodeInsertAtCursor, object: nil, userInfo: ["code": "NEW "])
        settle()
        XCTAssertEqual(left.content, "NEW original\n")
    }

    func testReplaceSelectionChangesOnlyTheFocusedPane() {
        for editor in editors(in: window.contentView!) { editor.setSelectedRange(NSRange(location: 0, length: 8)) }
        NotificationCenter.default.post(name: .applyCodeReplaceSelection, object: nil, userInfo: ["code": "changed"])
        settle()
        XCTAssertEqual(right.content, "changed\n")
        XCTAssertEqual(left.content, "original\n")
    }

    func testSelectionRequestIsAnsweredOnlyByTheFocusedPane() {
        for editor in editors(in: window.contentView!) { editor.setSelectedRange(NSRange(location: 0, length: 8)) }
        var answers: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: .editorSelectionResult, object: nil, queue: nil
        ) { answers.append($0.userInfo?["filePath"] as? String ?? "") }
        defer { NotificationCenter.default.removeObserver(observer) }
        NotificationCenter.default.post(name: .getEditorSelection, object: nil)
        settle()
        XCTAssertEqual(answers, [right.filePath])
    }

    private func document(_ name: String) throws -> DocumentModel {
        let file = root.appendingPathComponent(name)
        try "original\n".write(to: file, atomically: true, encoding: .utf8)
        return DocumentModel(filePath: file.path)
    }

    private func editors(in view: NSView) -> [NativeEditorTextView] {
        ((view as? NativeEditorTextView).map { [$0] } ?? []) + view.subviews.flatMap { editors(in: $0) }
    }

    private func settle() {
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }
}
