import AcceptanceSupport
import BurinCore
import XCTest
@testable import BurinApp

/// The outline in the real window, against a language server whose symbols are
/// the `func` lines of the text it was last sent.
@MainActor
final class OutlineRefreshTests: XCTestCase {
    private var window: MountedEditorWindow!
    private var secondWindow: MountedEditorWindow?

    override func tearDown() async throws {
        secondWindow?.close()
        secondWindow = nil
        window?.close()
        window = nil
        LSPManager.shared.stopAll()
    }

    func testAnEditReachesTheOutlineAndAClickStillJumpsToTheSymbol() throws {
        try openWindow()
        XCTAssertTrue(window.wait { self.isListed("alpha") && self.isListed("beta") }, "the outline never appeared")
        XCTAssertEqual(jumpLine("beta"), 4)

        let editor = try XCTUnwrap(window.textView)
        editor.insertText("func added() {}\n\n", replacementRange: NSRange(location: 0, length: 0))

        XCTAssertTrue(window.wait(10) { self.isListed("added") }, "a function that was typed is not listed")
        XCTAssertEqual(jumpLine("beta"), 6)
    }

    func testTheOutlineAppearsOnceTheServerHasLoadedTheProject() throws {
        try openWindow(indexing: true)
        window.settle(2)
        XCTAssertFalse(isListed("alpha"))

        // Nothing announces that a server has finished indexing, and the person
        // may not touch the file.
        try FileManager.default.removeItem(at: indexingMarker(in: window.directory))
        TestWait.until("the outline") { self.isListed("alpha") }
    }

    /// A project takes a while to open on a busy Mac. What it had open last time
    /// must not replace a file chosen meanwhile.
    func testAFileChosenWhileItsProjectOpensStaysOnScreen() throws {
        try openWindow()
        try "func gamma() {}\n".write(to: window.directory.appendingPathComponent("other.go"), atomically: true, encoding: .utf8)
        let workspace = Workspace(primary: WorkspaceRoot(path: window.directory.path))
        TestWait.until("the first window's file saved") {
            WorkspaceStateManager.shared.load(for: workspace)?.selectedFilePath == self.window.path("main.go")
        }

        let manager = RunConfigurationManager.shared
        let detect = manager.detectConfigurations
        let isChosen = DispatchSemaphore(value: 0)
        manager.detectConfigurations = { _ in isChosen.wait(); return [] }
        defer {
            manager.detectConfigurations = detect
            isChosen.signal()
        }
        let second = try MountedEditorWindow(beside: window)
        secondWindow = second
        let (selection, documents) = (second.services.selection, second.services.documents)
        TestWait.until("the project opening") { second.services.conversation.projectRoot == second.directory.path }
        selection.path = second.path("other.go")
        TestWait.until("the chosen file") { documents[second.path("other.go")] != nil }
        XCTAssertNil(documents[second.path("main.go")], "the project had finished opening")
        isChosen.signal()
        TestWait.until("the last time's file, in a tab") { documents[second.path("main.go")] != nil }

        XCTAssertEqual(selection.path, second.path("other.go"))
        TestWait.until("its symbols") { self.isListed("gamma", in: second) }
        XCTAssertFalse(isListed("beta", in: second))
        XCTAssertEqual(window.services.selection.path, window.path("main.go"), "the first window switched too")
    }

    /// The breadcrumbs still name the symbol around the caret.
    func testAHiddenOutlineBuildsNoRows() throws {
        try openWindow()
        XCTAssertTrue(window.wait { self.isListed("beta") }, "the outline never appeared")
        let outline = window.services.selection.outline

        NotificationCenter.default.post(name: .openTrustRecords, object: nil)
        window.settle(1)
        XCTAssertEqual(outline.rows, [], "the file sidebar is not on screen")

        let editor = try XCTUnwrap(window.textView)
        editor.insertText("func added() {}\n\n", replacementRange: NSRange(location: 0, length: 0))
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        XCTAssertTrue(window.wait(10) { outline.scope?.name == "added" }, "the breadcrumbs stopped following")
        XCTAssertEqual(outline.rows, [], "an edit built rows nobody sees")
    }

    func testEachWindowListsTheSymbolsOfItsOwnFile() throws {
        try openWindow()
        try "func gamma() {}\n".write(to: window.directory.appendingPathComponent("other.go"), atomically: true, encoding: .utf8)
        let second = try MountedEditorWindow(beside: window)
        secondWindow = second
        XCTAssertTrue(second.wait { second.services.conversation.projectRoot == second.directory.path })
        second.settle(1)
        second.services.selection.path = second.path("other.go")
        XCTAssertTrue(second.wait { self.isListed("gamma", in: second) }, "the second window lists nothing")
        XCTAssertTrue(window.wait { self.isListed("beta") })
        XCTAssertFalse(isListed("gamma"))
        XCTAssertFalse(isListed("beta", in: second))

        // An edit in one window leaves the other's list alone.
        let editor = try XCTUnwrap(window.textView)
        XCTAssertTrue(editor.string.contains("alpha"))
        editor.insertText("func added() {}\n\n", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(window.wait(10) { self.isListed("added") })
        second.settle(0.5)
        XCTAssertFalse(isListed("added", in: second))
        XCTAssertTrue(isListed("gamma", in: second))

        // With the same file in both, an edit in either reaches both lists.
        second.services.selection.path = window.path("main.go")
        XCTAssertTrue(second.wait { self.isListed("added", in: second) })
        XCTAssertFalse(isListed("gamma", in: second))
        let other = try XCTUnwrap(second.textView)
        other.insertText("func shared() {}\n\n", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(second.wait(10) { self.isListed("shared", in: second) })
        XCTAssertTrue(window.wait(10) { self.isListed("shared") }, "the other window kept the old list")
    }

    private func openWindow(indexing: Bool = false) throws {
        AccessibilityProbe.enable(for: self)
        window = try MountedEditorWindow(files: ["main.go": "func alpha() {}\n\n\nfunc beta() {}\n"]) { directory in
            // A trusted project's own `bin` is searched for servers first.
            let bin = directory.appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../../Fixtures/lsp-outline-server.py").standardizedFileURL
            try FileManager.default.copyItem(at: fixture, to: bin.appendingPathComponent("gopls"))
            if indexing { try Data().write(to: self.indexingMarker(in: directory)) }
            WorkspaceTrustStore().setTrustLevel(.trusted, forProjectRoot: directory.path)
        }
        XCTAssertTrue(window.wait { self.window.services.conversation.projectRoot == self.window.directory.path })
        window.settle(1)
        window.open("main.go")
    }

    private func indexingMarker(in directory: URL) -> URL {
        directory.appendingPathComponent("bin/gopls.indexing")
    }

    private func isListed(_ name: String, in window: MountedEditorWindow? = nil) -> Bool {
        !AccessibilityProbe.elements("Jump to symbol \(name)", in: (window ?? self.window).hosting).isEmpty
    }

    /// The line a click on `name` sends the editor to.
    private func jumpLine(_ name: String) -> Int? {
        let line = MutexBox<Int?>(initialState: nil)
        let token = NotificationCenter.default.addObserver(forName: .editorScrollToLine, object: nil, queue: nil) {
            let sent = $0.userInfo?["line"] as? Int
            line.withLock { $0 = sent }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        _ = AccessibilityProbe.elements("Jump to symbol \(name)", in: window.hosting).first?.accessibilityPerformPress()
        return line.withLock { $0 }
    }
}
