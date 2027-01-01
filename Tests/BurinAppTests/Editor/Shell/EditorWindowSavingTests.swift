import SwiftUI
import XCTest
@testable import BurinApp

/// Typing and File > Save in a whole editor window, offscreen.
@MainActor
final class EditorWindowSavingTests: XCTestCase {
    private var hosting: NSHostingView<EditorView>!
    private var window: NSWindow!
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("EditorWindowSaving-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "rules\n".write(to: folder.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: folder.path + "/CLAUDE.md", withDestinationPath: "AGENTS.md")
        hosting = NSHostingView(rootView: EditorView(
            initialProjectPath: nil, launchOptions: FirstRunLaunchOptions(arguments: []), services: EditorServices()
        ))
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
    }

    override func tearDown() async throws {
        window.contentView = nil
        window = nil
        hosting = nil
        try FileManager.default.removeItem(at: folder)
    }

    /// Not `async`: opening a file needs main-actor tasks to run, and none can
    /// while an `async` test turns the run loop.
    func testSavingAFileOpenedByItsLinkChangesTheRealFileAndKeepsTheLink() throws {
        let real = folder.path + "/AGENTS.md", link = folder.path + "/CLAUDE.md"
        wait(1) { false }
        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": link])
        wait { self.editor?.string == "rules\n" }
        let editor = try XCTUnwrap(editor)
        XCTAssertEqual(editor.string, "rules\n")

        for text in ["more ", "and more "] {
            editor.insertText(text, replacementRange: NSRange(location: 0, length: 0))
            let typed = editor.string
            XCTAssertTrue(typed.hasPrefix(text))
            // The editor hands over what was typed a moment later.
            wait { UnsavedChangesManager.shared.openDocuments[link]?.content == typed }
            MenuCommand.perform(.saveFile, keyWindow: window)
            wait { UnsavedChangesManager.shared.openDocuments[link]?.hasUnsavedChanges == false }

            XCTAssertEqual(UnsavedChangesManager.shared.openDocuments[link]?.hasUnsavedChanges, false, "nothing was saved")
            XCTAssertEqual(try? FileManager.default.destinationOfSymbolicLink(atPath: link), "AGENTS.md", "the link is gone")
            XCTAssertEqual(try String(contentsOfFile: real, encoding: .utf8), typed, "the real file")
            XCTAssertEqual(editor.string, typed, "the text in the window")
        }
    }

    private var editor: NativeEditorTextView? {
        func search(_ view: NSView) -> NativeEditorTextView? {
            view as? NativeEditorTextView ?? view.subviews.lazy.compactMap(search).first
        }
        return search(hosting)
    }

    private func wait(_ seconds: TimeInterval = 20, until isDone: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !isDone() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            hosting.layoutSubtreeIfNeeded()
        }
    }
}
