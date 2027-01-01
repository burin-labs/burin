import AcceptanceSupport
import SwiftUI
import BurinCore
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
        weak var closedSyntax: DocumentSyntax?
        weak var closedDocument: DocumentModel?
        let freeing = FreeingThread()
        try open("first.swift")
        try autoreleasepool {
            let view = try XCTUnwrap(editor(showing: "first.swift"))
            // Leave work queued behind a debounce when the tab closes.
            view.insertText("let edited = true\n", replacementRange: NSRange(location: 0, length: 0))
            closedView = view
            closedStorage = view.textStorage
            freeing.watch(try XCTUnwrap(view.textStorage))
            closedCoordinator = view.editorCoordinator
            closedSyntax = view.editorCoordinator?.syntax
            let document = try XCTUnwrap(UnsavedChangesManager.shared.openDocuments.first { $0.key.hasSuffix("first.swift") }?.value)
            closedDocument = document
            XCTAssertTrue(document.saveNow())
        }
        try open("second.swift")
        until("the closed editor freed", lastSeen: """
            view \(closedView != nil), text \(closedStorage != nil), coordinator \(closedCoordinator != nil)
            """) { closedView == nil && closedStorage == nil && closedCoordinator == nil }
        XCTAssertNil(closedView, "the view outlives switching away")
        XCTAssertNil(closedStorage, "the text and its layout outlive switching away")
        XCTAssertEqual(freeing.wasMain.withLock { $0 }, false, "freeing the text held up the main thread")
        XCTAssertNil(closedCoordinator, "the coordinator outlives switching away")
        XCTAssertNotNil(closedSyntax, "switching away dropped the syntax tree")

        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": path("first.swift")])
        until("the file again") { editor(showing: "first.swift") != nil }
        NotificationCenter.default.post(name: .closeTab, object: nil)
        until("the document freed") { closedDocument == nil }
        XCTAssertFalse(UnsavedChangesManager.shared.openDocuments.keys.contains { $0.hasSuffix("first.swift") }, "the tab never closed")
        XCTAssertNil(closedDocument, "the document outlives its tab")
        XCTAssertNil(closedSyntax, "the syntax tree outlives its tab")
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
        XCTAssertEqual(document.content, "let renamed = 1\n")
        document.discardEdits()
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

/// Records which thread frees an object.
private final class FreeingThread {
    let wasMain = MutexBox<Bool?>(initialState: nil)

    private final class Tag {
        let wasMain: MutexBox<Bool?>
        init(_ wasMain: MutexBox<Bool?>) { self.wasMain = wasMain }
        deinit { wasMain.withLock { $0 = Thread.isMainThread } }
    }

    func watch(_ object: NSObject) {
        objc_setAssociatedObject(object, "FreeingThread", Tag(wasMain), .OBJC_ASSOCIATION_RETAIN)
    }
}
