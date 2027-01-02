import AcceptanceSupport
import BurinCore
import LSPClient
import XCTest
@testable import BurinApp

/// With two projects open, a menu command works in the window in front only.
@MainActor
final class FrontWindowCommandTests: XCTestCase {
    private var windows: [MountedEditorWindow] = []
    private var remotes: URL!

    override func setUp() async throws {
        remotes = FileManager.default.temporaryDirectory
            .appendingPathComponent("Remotes-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: remotes, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for window in windows.reversed() { window.close() }
        windows = []
        try? FileManager.default.removeItem(at: remotes)
    }

    /// Real repositories, each with a remote in a folder of its own.
    func testPushSendsOnlyTheProjectInFront() throws {
        let one = try openRepository("one")
        let two = try openRepository("two")
        XCTAssertEqual(try pushed(), ["first", "first"])

        two.bringToFront()
        try push { try self.pushed()[1] == "second" }
        XCTAssertEqual(try pushed(), ["first", "second"], "Push also sent the project behind")

        try commit("third", in: two.directory)
        one.bringToFront()
        try push { try self.pushed()[0] == "second" }
        XCTAssertEqual(try pushed(), ["second", "second"], "Push also sent the project behind")

        // The window closed last had the keyboard last.
        try commit("third", in: one.directory)
        two.bringToFront()
        two.closeKeepingViews()
        try push { try self.pushed()[0] == "third" }
        XCTAssertEqual(try pushed(), ["third", "second"], "Push also sent the project of a closed window")
    }

    /// The project behind was replaced too, and its unsaved text went with it.
    func testARecentProjectOpensInFrontAndLeavesUnsavedTextBehindAlone() throws {
        let one = try openProject("one")
        one.open("one.txt")
        let document = try XCTUnwrap(one.services.documents.all[one.path("one.txt")])
        document.change(to: "not saved", basedOn: document.content)
        defer { document.discardEdits() }
        let two = try openProject("two")
        let next = remotes.appendingPathComponent("next")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)

        two.bringToFront()
        NotificationCenter.default.post(name: .openRecentProject, object: nil, userInfo: ["path": next.path])
        XCTAssertTrue(two.wait(60) { two.services.conversation.projectRoot == next.path }, "the project never opened")
        two.settle(1)
        XCTAssertEqual(one.fileSystem.rootPath, one.directory.path, "the project behind was replaced")
        XCTAssertEqual(one.services.documents.all[one.path("one.txt")]?.content, "not saved", "unsaved text was lost")
    }

    /// The folder used to stay that of the project opened last, also when its
    /// window was behind another or closed.
    func testALinkOpensOnlyFilesOfTheProjectInFront() throws {
        /// The app notes its project a moment after the window's chat does.
        func open(_ name: String) throws -> MountedEditorWindow {
            let window = try openProject(name)
            XCTAssertTrue(window.wait(60) { ProjectStateManager.shared.projectRoot == window.directory.path }, "\(name) never opened")
            return window
        }
        func mayOpen(_ window: MountedEditorWindow, _ name: String) -> Bool {
            FileLink.find(window.path(name), in: [AssistiveCommandRouter.projectRootProvider()].compactMap { $0 }) != nil
        }
        let one = try open("one")
        let two = try open("two")

        one.bringToFront()
        XCTAssertTrue(mayOpen(one, "one.txt"))
        XCTAssertFalse(mayOpen(two, "two.txt"), "a link reached the project behind")

        two.bringToFront()
        XCTAssertTrue(mayOpen(two, "two.txt"))
        two.closeKeepingViews()
        XCTAssertFalse(mayOpen(two, "two.txt"), "a link reached a project whose window is closed")
        one.closeKeepingViews()
        XCTAssertFalse(mayOpen(one, "one.txt"), "a link reached a project with no window open")
    }

    /// Explain and Edit with Assistant ask the editors for their selection.
    func testOnlyTheEditorInFrontAnswersForItsSelection() throws {
        for name in ["one", "two"] {
            let window = try openProject(name)
            window.open("\(name).txt")
            try XCTUnwrap(window.textView).selectAll(nil)
        }
        for answer in [Notification.Name.editorSelectionResult, .editorSelectionForInlineEdit] {
            let request: Notification.Name = answer == .editorSelectionResult ? .getEditorSelection : .getEditorSelectionForInlineEdit
            for (window, name) in zip(windows, ["one", "two"]) {
                window.bringToFront()
                // The window would send an answer to the assistant.
                let observed = Answers(to: answer)
                NotificationCenter.default.post(name: request, object: nil)
                window.settle(0.2)
                XCTAssertEqual(observed.texts, ["text of \(name)"])
            }
        }
    }

    /// An assistant, a debugger or a project works on while another is in front.
    func testAProjectBehindActsInItsOwnWindow() throws {
        let one = try openProject("one")
        let two = try openProject("two")
        one.open("one.txt")
        two.open("two.txt")
        try "new".write(to: one.directory.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        let frontProject = two.fileSystem.rootPath

        // The assistant shows the file it works on.
        let follow = AgentFollowState(projectRoot: one.directory.path, conversation: one.services.conversation)
        follow.open(AgentFollowObservation(
            id: "edit", toolCallID: "edit", toolName: "edit", toolKind: nil, filePath: one.path("new.txt"),
            displayPath: "new.txt", line: nil, column: nil, selection: nil, createdAt: Date()
        ))
        one.settle(1)
        XCTAssertEqual(one.services.selection.path, one.path("new.txt"))
        XCTAssertEqual(two.services.selection.path, two.path("two.txt"), "the assistant behind opened its file in front")

        // The debugger stops. There is one for the whole app.
        let debugger = DebugManager()
        debugger.window = one.services
        let frame = DAPStackFrame(
            id: 1, name: "main", source: DAPSource(name: "one.txt", path: one.path("one.txt")), line: 1, column: 1
        )
        Task { await debugger.selectFrame(frame) }
        one.settle(1)
        XCTAssertEqual(one.services.selection.path, one.path("one.txt"))
        XCTAssertEqual(two.services.selection.path, two.path("two.txt"), "the debugger behind opened its file in front")

        // The window the program was started from is gone.
        debugger.window = nil
        Task { await debugger.selectFrame(frame) }
        two.settle(1)
        XCTAssertEqual(two.services.selection.path, two.path("two.txt"), "a debugger without a window used the one in front")

        // The project behind moves to another folder.
        let next = remotes.appendingPathComponent("next")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        NotificationCenter.default.post(
            name: .openRecentProject, object: one.services.conversation, userInfo: ["path": next.path]
        )
        XCTAssertTrue(one.wait(60) { one.fileSystem.rootPath == next.path }, "the project behind did not move")
        XCTAssertEqual(two.fileSystem.rootPath, frontProject, "the project in front was switched")
    }

    /// Insert at Cursor, in a reply, changes a file.
    func testCodeFromAReplyGoesIntoTheEditorInFront() throws {
        let one = try openProject("one")
        let two = try openProject("two")
        one.open("one.txt")
        two.open("two.txt")
        NotificationCenter.default.post(name: .applyCodeInsertAtCursor, object: nil, userInfo: ["code": "new "])
        two.settle(0.5)
        let texts = try [one, two].map { try XCTUnwrap($0.textView).string }
        for window in [one, two] { window.services.documents.all.values.forEach { $0.discardEdits() } }
        XCTAssertEqual(texts[0], "text of one", "the file behind was changed")
        XCTAssertTrue(texts[1].contains("new "), "the file in front was not changed")
    }

    /// Attach Agent has a window of its own. It used to attach to the project
    /// opened last, wherever that was. No server answers here.
    func testAnAgentSessionIsAttachedToTheProjectInFront() throws {
        let one = try openProject("one")
        let two = try openProject("two")
        let request = try XCTUnwrap(LocalAgentConversationAttachRequest(
            sessionID: "session", baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1"))
        ))
        func notices(_ window: MountedEditorWindow) -> Int {
            window.services.conversation.entries.count { $0.text.contains("local agent session") }
        }
        one.bringToFront()
        NotificationCenter.default.post(name: .attachLocalAgentSessionToConversation, object: nil, userInfo: request.userInfo)
        TestWait.until("an answer in a chat") { notices(one) + notices(two) > 0 }
        XCTAssertGreaterThan(notices(one), 0, "the project in front was not asked")
        XCTAssertEqual(notices(two), 0, "the project opened last was attached")
    }

    /// A split editor has one that was used last, and that one takes the code.
    func testCodeFromAReplyGoesIntoOneHalfOfASplitEditor() throws {
        let window = try openProject("one")
        try "other".write(to: window.directory.appendingPathComponent("other.txt"), atomically: true, encoding: .utf8)
        window.open("one.txt")
        NotificationCenter.default.post(name: .splitEditorRight, object: nil)
        window.settle(0.5)
        window.open("other.txt")
        XCTAssertEqual(window.textViews.map(\.string), ["text of one", "other"])

        // Clicking into the text is enough to use the left one.
        let left = try XCTUnwrap(window.textViews.first)
        XCTAssertTrue(left.window?.makeFirstResponder(left) == true)
        window.settle(0.5)
        NotificationCenter.default.post(name: .applyCodeInsertAtCursor, object: nil, userInfo: ["code": "new "])
        window.settle(0.5)
        let texts = window.textViews.map(\.string)
        window.services.documents.all.values.forEach { $0.discardEdits() }
        XCTAssertTrue(texts.first?.contains("new ") == true, "the editor in use was not changed")
        XCTAssertEqual(texts.last, "other", "the other half was changed too")
    }

    /// While the palette or a menu has the keyboard, it always used to be the left one.
    func testAnAnswerAppearsInTheHalfOfASplitEditorThatWasUsedLast() throws {
        let window = try openProject("one")
        window.open("one.txt")
        NotificationCenter.default.post(name: .splitEditorRight, object: nil)
        TestWait.until("both halves") { window.textViews.count == 2 }
        let host = try XCTUnwrap(window.hosting.window)
        for (name, half) in zip(["right", "left"], window.textViews.reversed()) {
            XCTAssertTrue(host.makeFirstResponder(half))
            TestWait.until("the \(name) half in use") { half.editorCoordinator?.isFocusedPane == true }
            host.makeFirstResponder(nil)
            XCTAssertTrue(HoverTooltipWindow.editor(in: host) === half, "not the \(name) half")
        }
    }

    // MARK: -

    private func openProject(_ name: String) throws -> MountedEditorWindow {
        let window = try MountedEditorWindow(files: ["\(name).txt": "text of \(name)"])
        windows.append(window)
        window.settle(1)
        return window
    }

    private final class Answers: NSObject {
        private(set) var texts: [String] = []

        init(to name: Notification.Name) {
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(take), name: name, object: nil)
        }

        @objc private func take(_ notification: Notification) {
            texts.append(notification.userInfo?["selection"] as? String ?? "")
        }
    }

    private func openRepository(_ name: String) throws -> MountedEditorWindow {
        let remote = remotes.appendingPathComponent("\(name).git").path
        try git(["init", "-q", "--bare", "-b", "main", remote], in: remotes)
        let window = try MountedEditorWindow { directory in
            try self.git(["init", "-q", "-b", "main"], in: directory)
            try self.git(["remote", "add", "origin", remote], in: directory)
            try self.commit("first", in: directory)
            try self.git(["push", "-q", "-u", "origin", "main"], in: directory)
            try self.commit("second", in: directory)
            // Burin does not push from a folder that is not trusted.
            WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: directory.path)
        }
        windows.append(window)
        XCTAssertTrue(window.wait(600) {
            window.services.conversation.projectRoot == window.directory.path && window.services.conversation.openingWorkspace == nil
        }, "the project never finished opening")
        return window
    }

    /// Chooses Push, waits for the project in front, and then long enough to
    /// see another one being sent.
    private func push(until isPushed: () throws -> Bool) throws {
        MenuCommand.perform(.gitPush, keyWindow: nil)
        let window = try XCTUnwrap(windows.first)
        XCTAssertTrue(window.wait(60) { (try? isPushed()) == true }, "the project in front was not pushed")
        window.settle(2)
    }

    /// The last commit each remote has.
    private func pushed() throws -> [String] {
        try ["one", "two"].map {
            try git(["log", "-1", "--format=%s", "main"], in: remotes.appendingPathComponent("\($0).git"))
        }
    }

    private func commit(_ message: String, in directory: URL) throws {
        try message.write(to: directory.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try git(["add", "notes.txt"], in: directory)
        try git([
            "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
            "commit", "-q", "-m", message
        ], in: directory)
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(bytes: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
