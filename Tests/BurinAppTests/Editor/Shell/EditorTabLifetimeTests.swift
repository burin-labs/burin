import AcceptanceSupport
import SwiftUI
import XCTest
@testable import BurinApp

/// A closed tab must give back its text, layout and syntax tree. The window is
/// never shown; it only gives the views a place to live.
@MainActor
final class EditorTabLifetimeTests: XCTestCase {
    private var services: EditorServices!
    private var hosting: NSHostingView<EditorView>!
    private var window: NSWindow!
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("EditorTabLifetime-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        services = EditorServices()
        hosting = NSHostingView(rootView: EditorView(
            initialProjectPath: nil,
            launchOptions: FirstRunLaunchOptions(arguments: []),
            services: self.services
        ))
        let frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = frame
        settle(hosting)
    }

    override func tearDown() async throws {
        window.contentView = nil
        window = nil
        hosting = nil
        services = nil
        try FileManager.default.removeItem(at: directory)
    }

    func testClosingATabFreesItsEditorAndDocument() throws {
        weak var closedView: NativeEditorTextView?
        weak var closedStorage: NSTextStorage?
        weak var closedCoordinator: NativeCodeEditorView.Coordinator?
        weak var closedHighlighter: MultiLanguageHighlighter?
        weak var closedDocument: DocumentModel?
        // SwiftUI keeps the values the window's alerts were first built with, and
        // with them the documents open at that moment. That is one fixed set for
        // each window; every document opened later must go with its tab. So the
        // window has to be finished before the next file opens.
        try open("zero.swift")
        settle(hosting)
        try open("first.swift")
        try autoreleasepool {
            let view = try XCTUnwrap(editor(showing: "first.swift"))
            // Leave work queued behind a debounce when the tab closes.
            view.insertText("let edited = true\n", replacementRange: NSRange(location: 0, length: 0))
            closedView = view
            closedStorage = view.textStorage
            closedCoordinator = view.editorCoordinator
            closedHighlighter = view.editorCoordinator?.highlighter
            let document = try XCTUnwrap(UnsavedChangesManager.shared.openDocuments.first { $0.key.hasSuffix("first.swift") }?.value)
            closedDocument = document
            XCTAssertTrue(document.saveNow())
        }
        try open("second.swift")
        until("the closed editor freed", lastSeen: """
            view \(closedView != nil), text \(closedStorage != nil), coordinator \(closedCoordinator != nil), tree \(closedHighlighter != nil)
            """) { closedView == nil && closedStorage == nil && closedCoordinator == nil && closedHighlighter == nil }
        XCTAssertNil(closedView, "the view outlives switching away")
        XCTAssertNil(closedStorage, "the text and its layout outlive switching away")
        XCTAssertNil(closedCoordinator, "the coordinator outlives switching away")
        XCTAssertNil(closedHighlighter, "the syntax tree outlives switching away")

        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": path("first.swift")])
        until("the file again") { editor(showing: "first.swift") != nil }
        NotificationCenter.default.post(name: .closeTab, object: nil)
        until("the document freed") { closedDocument == nil }
        XCTAssertFalse(UnsavedChangesManager.shared.openDocuments.keys.contains { $0.hasSuffix("first.swift") }, "the tab never closed")
        XCTAssertNil(closedDocument, "the document outlives its tab")
    }

    /// Each window has its own open files. A rename must find a tab in any of
    /// them, or it writes to disk behind unsaved edits.
    func testARenameFindsUnsavedEditsInAnotherWindow() throws {
        try open("first.swift")
        let document = try XCTUnwrap(UnsavedChangesManager.shared.openDocuments.first { $0.key.hasSuffix("first.swift") }?.value)
        document.change(to: "let unsaved = 1\n", basedOn: document.content)
        let otherServices = EditorServices()
        let other = NSHostingView(rootView: EditorView(
            initialProjectPath: nil, launchOptions: FirstRunLaunchOptions(arguments: []), services: otherServices
        ))
        let otherWindow = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: true)
        otherWindow.isReleasedWhenClosed = false
        otherWindow.contentView = other
        defer { otherWindow.contentView = nil }
        settle(other)
        try open("second.swift")
        settle(other)

        try ProjectFileEditor.change(path("first.swift")) { $0.replacingOccurrences(of: "unsaved", with: "renamed") }
        XCTExpectFailure("Each window still replaces the shared list of open files with its own.") {
            XCTAssertEqual(document.content, "let renamed = 1\n")
        }
        document.undoManager.undo()
    }

    private func path(_ name: String) -> String { directory.appendingPathComponent(name).path }

    private func open(_ name: String) throws {
        let text = (1...3000).map { "let \(name.prefix(5))\($0) = \($0)" }.joined(separator: "\n")
        try text.write(toFile: path(name), atomically: true, encoding: .utf8)
        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": path(name)])
        until("\(name) open") { editor(showing: name) != nil }
    }

    private func editor(showing name: String) -> NativeEditorTextView? {
        func find(in view: NSView) -> NativeEditorTextView? {
            if let text = view as? NativeEditorTextView, text.string.contains("let \(name.prefix(5))1 ") { return text }
            return view.subviews.lazy.compactMap(find(in:)).first
        }
        return find(in: hosting)
    }

    private func until(
        _ what: String, line: UInt = #line, lastSeen: @autoclosure () -> String = "", _ reached: () -> Bool
    ) {
        TestWait.until(what, line: line, lastSeen: lastSeen()) {
            // What a look at the views leaves behind must not keep them alive.
            autoreleasepool {
                hosting.layoutSubtreeIfNeeded()
                return reached()
            }
        }
    }

    /// A window has no state that says it has finished building its views.
    private func settle(_ window: NSView) {
        func count(_ view: NSView) -> Int { view.subviews.reduce(1) { $0 + count($1) } }
        TestWait.steady("the window's views", turns: 30) {
            autoreleasepool {
                window.layoutSubtreeIfNeeded()
                return count(window)
            }
        }
    }
}
