import BurinCore
import XCTest
@testable import BurinApp

/// The outline in the real window, against a language server whose symbols are
/// the `func` lines of the text it was last sent.
@MainActor
final class OutlineRefreshTests: XCTestCase {
    private var window: MountedEditorWindow!

    override func tearDown() async throws {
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
        window.settle(0.5)
        announceSettledText()

        XCTAssertTrue(window.wait(5) { self.isListed("added") }, "a function that was typed is not listed")
        XCTAssertEqual(jumpLine("beta"), 6)
    }

    func testTheOutlineAppearsOnceTheServerHasLoadedTheProject() throws {
        try openWindow(indexing: true)
        window.settle(2)
        XCTAssertFalse(isListed("alpha"))

        try FileManager.default.removeItem(at: indexingMarker(in: window.directory))
        announceSettledText()
        XCTAssertTrue(window.wait(5) { self.isListed("alpha") }, "the outline stays empty")
    }

    private func openWindow(indexing: Bool = false) throws {
        AccessibilityProbe.enable()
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

    /// The editor posts this once the server has the current text.
    private func announceSettledText() {
        NotificationCenter.default.post(
            name: .editorTextSettled, object: nil, userInfo: ["filePath": window.path("main.go")]
        )
    }

    private func isListed(_ name: String) -> Bool {
        !AccessibilityProbe.elements("Jump to symbol \(name)", in: window.hosting).isEmpty
    }

    /// The line a click on `name` sends the editor to.
    private func jumpLine(_ name: String) -> Int? {
        var line: Int?
        let token = NotificationCenter.default.addObserver(forName: .editorScrollToLine, object: nil, queue: nil) {
            line = $0.userInfo?["line"] as? Int
        }
        defer { NotificationCenter.default.removeObserver(token) }
        _ = AccessibilityProbe.elements("Jump to symbol \(name)", in: window.hosting).first?.accessibilityPerformPress()
        return line
    }
}
