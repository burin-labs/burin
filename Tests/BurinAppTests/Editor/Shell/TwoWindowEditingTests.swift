import XCTest
@testable import BurinApp

/// Two windows can show one file. They share its text and nothing else.
@MainActor
final class TwoWindowEditingTests: XCTestCase {
    private var windows: [MountedEditorWindow] = []

    override func tearDown() async throws {
        for window in windows.reversed() {
            window.services.documents.all.values.forEach { $0.discardEdits() }
            window.close()
        }
        windows = []
    }

    func testAClosedWindowLetsGoOfWhatItHeld() throws {
        weak var services: EditorServices?
        try autoreleasepool {
            let window = try MountedEditorWindow(files: ["first.txt": "one\n"])
            XCTAssertTrue(window.wait { window.fileSystem.rootPath != nil }, "the project never opened")
            let file = window.path("first.txt")
            // A window answers this once it has started, so it closes with everything in place.
            window.services.take(.openFile(path: file, projectPath: window.directory.path))
            XCTAssertTrue(window.wait { window.services.conversation.activeFilePath == file }, "the file never opened")
            services = window.services
            // The hook that lets a test drive the app holds the last window.
            EditorAutomationRuntime.resetForTests()
            window.closeKeepingViews()
            window.close()
        }
        let end = Date().addingTimeInterval(15)
        while services != nil, Date() < end {
            autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
        }
        XCTAssertNil(services, "the closed window's objects are still held")
    }

    func testTypingInOneWindowLeavesTheOthersCaretAndScrollAlone() throws {
        let lines = (1...400).map { "line \($0)" }
        let first = try MountedEditorWindow(files: ["shared.txt": lines.joined(separator: "\n")], opensProject: false)
        let second = try MountedEditorWindow(beside: first, opensProject: false)
        windows = [first, second]
        for window in windows { window.settle(1) }
        first.open("shared.txt")
        second.open("shared.txt")
        XCTAssertTrue(second.wait { second.textView != nil })
        let (typed, watched) = (try XCTUnwrap(first.textView), try XCTUnwrap(second.textView))
        func start(ofLine line: Int) -> Int { (watched.string as NSString).range(of: "line \(line)\n").location }
        func topLine() -> String {
            let top = watched.characterIndexForInsertion(at: CGPoint(x: 40, y: watched.visibleRect.minY + 4))
            let text = watched.string as NSString
            return text.substring(with: text.lineRange(for: NSRange(location: top, length: 0)))
        }

        typed.setSelectedRange(NSRange(location: start(ofLine: 5), length: 0))
        watched.setSelectedRange(NSRange(location: start(ofLine: 300), length: 0))
        watched.scrollRangeToVisible(watched.selectedRange())
        second.settle(0.5)
        XCTAssertEqual(first.services.caret.line, 5)
        XCTAssertEqual(second.services.caret.line, 300)
        let top = topLine()
        XCTAssertGreaterThan(watched.visibleRect.minY, 1000, "the second window never scrolled")

        typed.insertText("new\n", replacementRange: typed.selectedRange())
        XCTAssertTrue(second.wait(5) { watched.string == typed.string }, "the other window kept the old text")
        second.settle(0.5)
        XCTAssertEqual(watched.selectedRange().location, start(ofLine: 300), "the caret left its line")
        XCTAssertEqual(second.services.caret.line, 301)
        XCTAssertEqual(first.services.caret.line, 6)
        XCTAssertEqual(topLine(), top, "the text scrolled")

        // Undo in the other window takes the edit back in both.
        XCTAssertTrue(try XCTUnwrap(second.services.documents.all.values.first).undoManager.canUndo)
        watched.undo(nil)
        XCTAssertTrue(first.wait(5) { typed.string == lines.joined(separator: "\n") })
        XCTAssertEqual(watched.string, typed.string)
        // Then typing on in the first and undoing there still lands in the right place.
        typed.setSelectedRange(NSRange(location: 0, length: 0))
        typed.insertText("top ", replacementRange: typed.selectedRange())
        XCTAssertTrue(second.wait(5) { watched.string.hasPrefix("top line 1\n") })
        typed.undo(nil)
        XCTAssertTrue(second.wait(5) { watched.string == lines.joined(separator: "\n") }, String(watched.string.prefix(40)))
    }

    func testZoomingTakesOneStepHoweverManyWindowsAreOpen() throws {
        let zoom = BurinZoom.shared
        let (saved, defaults) = (zoom[.ui], zoom.defaults)
        zoom.defaults = nil
        defer { zoom[.ui] = saved; zoom.defaults = defaults }
        zoom[.ui] = 0
        let first = try MountedEditorWindow(files: ["shared.txt": "text"], opensProject: false)
        windows = [first, try MountedEditorWindow(beside: first, opensProject: false)]
        for window in windows { window.settle(1) }
        func step(after command: Notification.Name) -> Int {
            MenuCommand.perform(command, keyWindow: nil)
            for window in windows { window.settle(0.2) }
            return zoom[.ui]
        }
        XCTAssertEqual(step(after: .zoomIn), 1)
        XCTAssertEqual(step(after: .zoomIn), 2)
        XCTAssertEqual(step(after: .zoomOut), 1)
        XCTAssertEqual(step(after: .zoomReset), 0)
    }

    /// The second window opens files and changes tabs; the first one's unsaved
    /// text must keep its copy, also once its window has closed.
    func testAWindowKeepsTheCrashCopiesOfTheOther() throws {
        let wasOn = AutoSaveService.shared.isEnabled
        AutoSaveService.shared.isEnabled = true
        defer { AutoSaveService.shared.isEnabled = wasOn }
        try typeInTheFirstOfTwoProjects()
        let (one, two) = (windows[0].directory, windows[1].directory)
        let folder = one.appendingPathComponent("copies")
        let copies = CrashCopies(folder: folder)
        func offered(in project: URL) -> [String] {
            UnsavedChangesManager.shared.updateCrashCopies(copies)
            copies.finish()
            let read = expectation(description: "the copies are read")
            var files: [RecoverableFile] = []
            Task {
                files = await CrashCopies(folder: folder).left(in: project.path)
                read.fulfill()
            }
            wait(for: [read], timeout: 60)
            // Other tests can have left unsaved documents of their own.
            return files.filter { $0.originalPath.hasPrefix(one.path) }
                .map { URL(fileURLWithPath: $0.originalPath).lastPathComponent }.sorted()
        }
        // `both.txt` was opened in each window, `first.txt` only in the first.
        XCTAssertEqual(offered(in: one), ["both.txt", "first.txt"])
        XCTAssertEqual(offered(in: two), ["both.txt"])

        try FileManager.default.removeItem(at: folder)
        windows[0].closeKeepingFiles()
        XCTAssertEqual(offered(in: one), ["both.txt", "first.txt"], "after the first window closed")
        XCTAssertEqual(offered(in: two), ["both.txt"], "after the first window closed")
    }

    private func typeInTheFirstOfTwoProjects() throws {
        let first = try MountedEditorWindow(files: ["first.txt": "1", "both.txt": "2"])
        windows = [first]
        first.settle(1)
        first.open("first.txt")
        let second = try MountedEditorWindow(files: ["second.txt": "3"])
        windows.append(second)
        second.settle(1)
        first.open("both.txt")
        second.open("both.txt", of: first)
        second.open("second.txt")
        for (name, text) in [("first.txt", "1"), ("both.txt", "2")] {
            let document = try XCTUnwrap(first.services.documents.all[first.path(name)])
            document.change(to: text + " typed", basedOn: text)
        }
        XCTAssertNil(second.services.documents.all[first.path("first.txt")])
        XCTAssertNotNil(second.services.documents.all[first.path("both.txt")])
        second.settle(0.5)
    }
}
