import AcceptanceSupport
import XCTest
@testable import BurinApp

/// Another folder takes the place of the one that is open in a window: chosen
/// as a worktree of the project, or opened like any folder.
@MainActor
final class FolderSwitchTests: XCTestCase {
    private var window: MountedEditorWindow!
    /// Its name begins with the other folder's, as a worktree's often does.
    private var other: String { window.directory.path + "-worktree" }
    private let ask = LeaveProjectQuestion.ask

    override func tearDown() async throws {
        LeaveProjectQuestion.ask = ask
        guard let window else { return }
        window.services.documents.all.values.forEach { $0.discardEdits() }
        for folder in [window.directory.path, other] {
            WorkspaceStateManager.shared.clear(for: Workspace(primaryPath: folder))
        }
        try? FileManager.default.removeItem(atPath: other)
        window.close()
        self.window = nil
    }

    func testSavingAfterAWorktreeIsChosenWritesIntoThatWorktree() throws {
        try savesIntoTheOtherFolder { window.hosting.rootView.switchToWorktree($0) }
    }

    func testSavingAfterAnotherFolderIsOpenedWritesIntoThatFolder() throws {
        try savesIntoTheOtherFolder { window.fileSystem.openFolder(at: $0) }
    }

    func testCancelKeepsTheWorktreeItsFilesAndTheText() throws {
        try openWindow()
        let document = try XCTUnwrap(window.services.documents[window.path("small.c")])
        document.change(to: "typed\n", basedOn: document.content)
        var questions: [[String]] = []
        LeaveProjectQuestion.ask = { files, _ in
            questions.append(files)
            return .cancel
        }
        window.hosting.rootView.switchToWorktree(other)
        window.settle(1)
        XCTAssertEqual(questions, [["small.c"]])
        XCTAssertEqual(window.fileSystem.rootPath, window.directory.path)
        XCTAssertEqual(window.services.conversation.projectRoot, window.directory.path)
        XCTAssertEqual(window.services.selection.path, window.path("small.c"))
        XCTAssertTrue(window.services.documents[window.path("small.c")] === document)
        XCTAssertEqual(document.content, "typed\n")
        XCTAssertEqual(text(window.path("small.c")), "in the first\n")
    }

    /// The path bar names the folder a file is saved to.
    func testThePathBarNamesTheFoldersTheFileIsIn() {
        func folders(_ file: String) -> [String] {
            BreadcrumbsView(projectName: "app", filePath: file, projectRoot: "/work/app").segments.map(\.label)
        }
        XCTAssertEqual(folders("/work/app/small.c"), ["app", "small.c"])
        XCTAssertEqual(folders("/work/app/Sources/Core/a.c"), ["app", "Sources", "Core", "a.c"])
        XCTAssertEqual(folders("/work/app-worktree/small.c"), ["app-worktree", "small.c"])
        XCTAssertEqual(folders("/elsewhere/notes/b.txt"), ["notes", "b.txt"])
    }

    private func savesIntoTheOtherFolder(line: UInt = #line, _ open: (String) -> Void) throws {
        try openWindow()
        let (here, there) = (window.path("small.c"), other + "/small.c")
        open(other)
        TestWait.until("the other folder's tabs", line: line) { window.services.documents[there] != nil }
        window.settle(0.5)
        XCTAssertNil(window.services.documents[here], "a file of the folder left is still open", line: line)
        XCTAssertEqual(window.services.selection.path, there, line: line)

        // Whatever is in front is what a person would type into.
        let shown = try XCTUnwrap(window.services.selection.path, line: line)
        let document = try XCTUnwrap(window.services.documents[shown], line: line)
        document.change(to: "typed\n", basedOn: document.content)
        window.bringToFront()
        NotificationCenter.default.post(name: .saveFile, object: nil)
        TestWait.until("the save", line: line) { !document.hasUnsavedChanges }
        XCTAssertEqual(text(there), "typed\n", line: line)
        XCTAssertEqual(text(here), "in the first\n", "saved into the folder left", line: line)

        open(window.directory.path)
        TestWait.until("the first folder's tabs again", line: line) { window.services.documents[here] != nil }
        window.settle(0.5)
        XCTAssertNil(window.services.documents[there], "a file of the folder left is still open", line: line)
    }

    /// Both folders have the same file, and the other one's is its saved tab.
    private func openWindow() throws {
        window = try MountedEditorWindow(files: ["small.c": "in the first\n"])
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        try "in the other\n".write(toFile: other + "/small.c", atomically: true, encoding: .utf8)
        var state = WorkspaceState.empty
        state.openTabPaths = [other + "/small.c"]
        state.selectedFilePath = other + "/small.c"
        WorkspaceStateManager.shared.saveImmediately(state: state, for: Workspace(primaryPath: other))
        TestWait.until("the first folder") { window.fileSystem.rootPath == window.directory.path }
        window.open("small.c")
        // Burin keeps a project's tabs only from the time its last ones are back.
        TestWait.until("the first folder's tabs kept") {
            WorkspaceStateManager.shared.load(for: Workspace(primaryPath: window.directory.path))?.openTabPaths
                == [window.path("small.c")]
        }
    }

    private func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
}
