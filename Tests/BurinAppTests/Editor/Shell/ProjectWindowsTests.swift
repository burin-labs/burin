import SwiftUI
import XCTest
@testable import BurinApp

#if DEBUG
/// Two project windows at once: a command acts in the one in front, a closed
/// window is gone, and no project goes away with unsaved work unasked.
///
/// The tests are synchronous: opening a project needs main-actor tasks to run,
/// and none can while an `async` test pumps the run loop. `WindowCommands`
/// exists in debug builds only.
@MainActor
final class ProjectWindowsTests: XCTestCase {
    /// Holds nothing the window owns, so a test can see the window let go.
    @MainActor
    private final class TestWindow {
        final class DockableWindow: NSWindow {
            var isInDock = false
            override var isMiniaturized: Bool { isInDock }
            override func makeKeyAndOrderFront(_ sender: Any?) { isInDock = false }
        }

        let window: DockableWindow
        weak var services: EditorServices?

        init() {
            window = DockableWindow(
                contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true
            )
            window.isReleasedWhenClosed = false
            let options = FirstRunLaunchOptions(arguments: [])
            window.contentView = NSHostingView(rootView: ProjectWindowContent { [weak self] in
                EditorView(initialProjectPath: nil, launchOptions: options, services: {
                    let services = EditorServices()
                    self?.services = services
                    return services
                }())
            })
            window.contentView?.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        }

        /// Offscreen windows never get the keyboard, so say it did.
        func bringToFront() {
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        }
    }

    private var windows: [TestWindow] = []
    private var directory: URL!
    private var asked: [(files: [String], stopsReply: Bool)] = []
    private var answer = LeaveProjectQuestion.Answer.cancel

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectWindows-\(UUID().uuidString)").resolvingSymlinksInPath()
        for name in ["one", "two", "three"] {
            let project = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try "saved".write(to: project.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        }
        LeaveProjectQuestion.ask = { [unowned self] files, stopsReply in
            asked.append((files, stopsReply))
            return answer
        }
    }

    override func tearDown() async throws {
        WindowCommands.intercept = nil
        for window in windows {
            if let id = window.services?.id { UnsavedChangesManager.shared.setOpenDocuments([:], in: id) }
            window.window.close()
        }
        windows = []
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Commands

    func testEveryCommandReachesTheFrontWindowOnce() throws {
        let (welcome, project) = (try open(nil), try open("one"))
        let commands: [Notification.Name] = [
            .openFolder, .openRecentProject, .newProject, .newFile, .saveFile, .saveAllFiles, .closeTab, .nextTab,
            .previousTab, .commandPalette, .openProjectSearch, .symbolSearch, .toggleTerminal, .newTerminalTab,
            .toggleSidebar, .toggleFileSidebar, .toggleDiffView, .toggleDebugSidebar, .toggleDebugBar,
            .toggleSessionPane, .runLastBuildCommand, .runSelectedConfiguration, .startDebugging, .debugPlayCurrent,
            .gitCommit, .gitPush, .gitPull, .restartCurrentLSP, .restartAllLSP, .addRootToWorkspace,
            .reanchorWorkspace, .manageWorktrees, .openHomeDashboard, .zoomIn, .zoomOut, .zoomReset, .showAbout,
            .splitEditorRight, .splitEditorDown, .revealProjectInFinder, .openRepoWithHandoff, .fileTreeOpenPreview,
            .openFileInEditor
        ]
        var taken: [EditorServices?] = []
        WindowCommands.intercept = { _, services in taken.append(services) }
        for front in [welcome, project] {
            front.bringToFront()
            for command in commands {
                taken = []
                NotificationCenter.default.post(name: command, object: nil)
                XCTAssertEqual(taken.count, 1, command.rawValue)
                XCTAssertTrue(taken.allSatisfy { $0 === front.services }, "\(command.rawValue) went to the window behind")
            }
        }

        welcome.bringToFront()
        welcome.window.close()
        settle(1)
        for command in commands {
            taken = []
            NotificationCenter.default.post(name: command, object: nil)
            XCTAssertEqual(taken.count, 1, "\(command.rawValue) after a window closed")
            XCTAssertTrue(taken.allSatisfy { $0 === project.services }, command.rawValue)
        }
        taken = []
    }

    func testOpenFolderAsksOnceAndLeavesTheOtherProjectAlone() throws {
        let (welcome, project) = (try open(nil), try open("one"))
        let choose = FileSystemModel.chooseFolder
        defer { FileSystemModel.chooseFolder = choose }
        var dialogs = 0
        func openFolder(_ name: String, in front: TestWindow) {
            dialogs = 0
            FileSystemModel.chooseFolder = { [directory] in
                dialogs += 1
                return directory?.appendingPathComponent(name)
            }
            front.bringToFront()
            NotificationCenter.default.post(name: .openFolder, object: nil)
            wait { front.services?.conversation.projectRoot == self.path(name) }
            XCTAssertEqual(dialogs, 1)
            XCTAssertEqual(front.services?.conversation.projectRoot, path(name))
        }

        openFolder("two", in: welcome)
        XCTAssertEqual(project.services?.conversation.projectRoot, path("one"))
        openFolder("three", in: project)
        XCTAssertEqual(welcome.services?.conversation.projectRoot, path("two"))

        project.window.close()
        settle(1)
        openFolder("one", in: welcome)
        XCTAssertTrue(asked.isEmpty, "nothing was unsaved")
    }

    func testSaveWritesOnlyTheFrontWindowsFile() throws {
        let (behind, front) = (try open("one"), try open("two"))
        try edit(behind, "one/notes.txt")
        try edit(front, "two/notes.txt")
        front.bringToFront()
        NotificationCenter.default.post(name: .saveFile, object: nil)
        wait { self.text("two/notes.txt") == "edited" }
        XCTAssertEqual(text("two/notes.txt"), "edited")
        settle(0.5)
        XCTAssertEqual(text("one/notes.txt"), "saved")
    }

    func testPushRunsOnceInTheFrontProject() throws {
        let (log, tools) = (path("pushes.txt"), path("tools"))
        try FileManager.default.createDirectory(atPath: tools, withIntermediateDirectories: true)
        let script = "#!/bin/sh\n[ \"$1\" = push ] && pwd >> '\(log)'\nexit 0\n"
        try script.write(toFile: tools + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tools + "/git")
        let searchPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PATH", tools + ":" + searchPath, 1)
        defer { setenv("PATH", searchPath, 1) }

        let (one, two) = (try open("one"), try open("two"))
        for (front, name) in [(two, "two"), (one, "one")] {
            try? FileManager.default.removeItem(atPath: log)
            front.bringToFront()
            MenuCommand.perform(.gitPush, keyWindow: front.window)
            wait { self.text("pushes.txt") != nil }
            settle(1)
            let folders = text("pushes.txt")?.split(separator: "\n").map { ($0 as NSString).lastPathComponent }
            XCTAssertEqual(folders, [name])
        }
    }

    func testAWindowInTheDockComesBackForACommandOnlyWhenItIsTheLastOne() throws {
        let (one, two) = (try open("one"), try open("two"))
        two.window.isInDock = true
        XCTAssertEqual(one.services?.isInFront, true)
        MenuCommand.perform(.toggleSidebar, keyWindow: nil)
        XCTAssertTrue(two.window.isInDock)

        one.window.isInDock = true
        XCTAssertEqual(two.services?.isInFront, true)
        MenuCommand.perform(.toggleSidebar, keyWindow: nil)
        XCTAssertFalse(two.window.isInDock)
    }

    /// Settings can be the only window left.
    func testWithoutAProjectWindowOpenFolderOpensOneAndTheRestAreDim() throws {
        XCTAssertTrue(ProjectWindows.shared.isEmpty)
        for command in [Notification.Name.saveFile, .gitPush, .closeTab, .toggleTerminal] {
            XCTAssertFalse(ProjectWindows.shared.canTake(command), command.rawValue)
        }
        let choose = FileSystemModel.chooseFolder
        defer { FileSystemModel.chooseFolder = choose }
        var dialogs = 0
        FileSystemModel.chooseFolder = { [directory] in
            dialogs += 1
            return directory?.appendingPathComponent("one")
        }
        var opened: TestWindow?
        MenuCommand.perform(.openFolder, keyWindow: nil) {
            let window = TestWindow()
            windows.append(window)
            opened = window
        }
        XCTAssertNotNil(opened)
        wait { opened?.services?.conversation.projectRoot == self.path("one") }
        XCTAssertEqual(opened?.services?.conversation.projectRoot, path("one"))
        XCTAssertEqual(dialogs, 1)
        XCTAssertTrue(ProjectWindows.shared.canTake(.saveFile))
    }

    // MARK: - Leaving a project

    func testAnotherFolderDoesNotReplaceUnsavedWorkUnasked() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        func openTwo() {
            NotificationCenter.default.post(name: .openRecentProject, object: nil, userInfo: ["path": path("two")])
            settle(1)
        }

        answer = .cancel
        openTwo()
        XCTAssertEqual(asked.map(\.files), [["notes.txt"]])
        XCTAssertEqual(window.services?.conversation.projectRoot, path("one"))
        XCTAssertEqual(unsaved(window), ["edited"])

        answer = .save
        openTwo()
        wait { window.services?.conversation.projectRoot == self.path("two") }
        XCTAssertEqual(text("one/notes.txt"), "edited")
        XCTAssertEqual(window.services?.conversation.projectRoot, path("two"))
        XCTAssertEqual(asked.count, 2)
    }

    func testAFileThatCannotBeSavedKeepsTheProjectOpen() throws {
        let window = try open("one")
        let report = LeaveProjectQuestion.reportFailure
        var failed: [String] = []
        LeaveProjectQuestion.reportFailure = { failed = $0 }
        defer { LeaveProjectQuestion.reportFailure = report }
        let document = try edit(window, "one/notes.txt")
        // A folder in the file's place cannot be written over.
        document.stopWatching()
        try FileManager.default.removeItem(atPath: path("one/notes.txt"))
        try FileManager.default.createDirectory(atPath: path("one/notes.txt/inside"), withIntermediateDirectories: true)
        answer = .save
        NotificationCenter.default.post(name: .openRecentProject, object: nil, userInfo: ["path": path("two")])
        settle(1)
        XCTAssertEqual(failed, ["notes.txt"])
        XCTAssertEqual(window.services?.conversation.projectRoot, path("one"))
        XCTAssertEqual(unsaved(window), ["edited"])
    }

    func testAReplyBeingWrittenIsNotStoppedUnasked() throws {
        let window = try open("one")
        window.services?.conversation.runtimeState.isProcessing = true
        answer = .cancel
        NotificationCenter.default.post(name: .openRecentProject, object: nil, userInfo: ["path": path("two")])
        settle(1)
        XCTAssertEqual(asked.map(\.stopsReply), [true])
        XCTAssertEqual(window.services?.conversation.projectRoot, path("one"))
        XCTAssertEqual(window.services?.conversation.isProcessing, true)
        window.services?.conversation.runtimeState.isProcessing = false
    }

    func testTheQuestionNamesTheFilesAndWhatStops() {
        let one = LeaveProjectQuestion.makeAlert(["notes.txt"], stopsReply: true)
        XCTAssertTrue(one.messageText.contains("notes.txt"))
        XCTAssertTrue(one.informativeText.contains(L10n.LeaveProject.stopsReply))
        XCTAssertEqual(one.buttons.map(\.title), [L10n.Dialog.save, L10n.Dialog.cancel, L10n.Dialog.dontSave])
        let many = LeaveProjectQuestion.makeAlert((1...11).map { "file\($0)" }, stopsReply: false)
        XCTAssertTrue(many.informativeText.contains("file8"))
        XCTAssertTrue(many.informativeText.contains("+3"))
        XCTAssertFalse(many.informativeText.contains(L10n.LeaveProject.stopsReply))
    }

    func testAnUntitledFileAsksWhereAndCancellingKeepsIt() throws {
        let window = try open("one")
        let document = try edit(window, "one/notes.txt")
        document.markAsUnsavedDraft()
        let choose = LeaveProjectQuestion.chooseLocation
        defer { LeaveProjectQuestion.chooseLocation = choose }
        answer = .save
        LeaveProjectQuestion.chooseLocation = { _ in nil }
        XCTAssertEqual(window.services?.mayCloseWindow(), false)
        XCTAssertEqual(unsaved(window), ["edited"])

        let chosen = directory.appendingPathComponent("chosen.txt")
        LeaveProjectQuestion.chooseLocation = { _ in chosen }
        XCTAssertEqual(window.services?.mayCloseWindow(), true)
        XCTAssertEqual(text("chosen.txt"), "edited")
    }

    func testQuittingAsksOnceForEveryWindow() throws {
        let (one, two) = (try open("one"), try open("two"))
        try edit(one, "one/notes.txt")
        try edit(two, "two/notes.txt")
        one.window.isInDock = true
        two.services?.conversation.runtimeState.isProcessing = true
        defer { two.services?.conversation.runtimeState.isProcessing = false }

        answer = .cancel
        XCTAssertEqual(UnsavedChangesManager.shared.promptForUnsavedChanges(), .terminateCancel)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.stopsReply, true)
        XCTAssertEqual(unsaved(one) + unsaved(two), ["edited", "edited"])

        // One file that cannot be written stops the quit; the other is saved.
        let report = LeaveProjectQuestion.reportFailure
        LeaveProjectQuestion.reportFailure = { _ in }
        defer { LeaveProjectQuestion.reportFailure = report }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path("two"))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path("two")) }
        answer = .save
        XCTAssertEqual(UnsavedChangesManager.shared.promptForUnsavedChanges(), .terminateCancel)
        XCTAssertEqual(text("one/notes.txt"), "edited")
        XCTAssertEqual(unsaved(two), ["edited"])

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path("two"))
        XCTAssertEqual(UnsavedChangesManager.shared.promptForUnsavedChanges(), .terminateNow)
        XCTAssertEqual(text("two/notes.txt"), "edited")
    }

    func testAFileInTwoWindowsIsAskedAboutWithTheLastOne() throws {
        let (first, last) = (try open("one"), try open("one"))
        let copy = try edit(first, "one/notes.txt")
        try edit(last, "one/notes.txt")
        XCTAssertEqual(first.services?.mayLeaveProject(), true)
        XCTAssertTrue(asked.isEmpty, "the other window holds the same edits")

        // Different edits are not the same file twice.
        copy.content = "something else"
        XCTAssertEqual(first.services?.mayLeaveProject(), false)
        XCTAssertEqual(asked.count, 1)
        copy.content = "edited"

        first.window.close()
        settle(0.5)
        XCTAssertEqual(last.services?.mayLeaveProject(), false)
        XCTAssertEqual(asked.count, 2)
    }

    // MARK: - Closing

    func testTheCloseButtonAsksAboutUnsavedWork() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        var isClosed = false
        let token = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window.window, queue: nil
        ) { _ in isClosed = true }
        defer { NotificationCenter.default.removeObserver(token) }
        let button = try XCTUnwrap(window.window.standardWindowButton(.closeButton))

        answer = .cancel
        button.performClick(nil)
        settle(0.5)
        XCTAssertFalse(isClosed)
        XCTAssertEqual(unsaved(window), ["edited"])

        answer = .discard
        button.performClick(nil)
        settle(0.5)
        XCTAssertTrue(isClosed)
        XCTAssertEqual(asked.count, 2)
        XCTAssertFalse(UnsavedChangesManager.shared.hasUnsavedChanges, "quitting would ask again")
        XCTAssertEqual(text("one/notes.txt"), "saved")
    }

    /// Something other than the close button closed the window.
    func testEditsNobodyWasAskedAboutStillCountWhenBurinQuits() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        let id = try XCTUnwrap(window.services?.id)
        window.window.close()
        settle(1)
        XCTAssertEqual(UnsavedChangesManager.shared.unsavedDocuments(in: id).map(\.content), ["edited"])
        UnsavedChangesManager.shared.setOpenDocuments([:], in: id)
    }

    func testAClosedWindowLetsGoOfItsServices() throws {
        let staying = try open("one")
        let closing = try open("two")
        weak let services = closing.services
        weak let conversation = closing.services?.conversation
        weak let git = closing.services?.gitService
        weak let sidebar = closing.services?.harnSidebarStore
        XCTAssertNotNil(services)
        closing.window.close()
        wait { services == nil && conversation == nil && git == nil && sidebar == nil }
        XCTAssertNil(services)
        XCTAssertNil(conversation)
        XCTAssertNil(git)
        XCTAssertNil(sidebar)
        XCTAssertEqual(staying.services?.isInFront, true)
    }

    // MARK: -

    private func path(_ name: String) -> String { directory.appendingPathComponent(name).path }
    private func text(_ name: String) -> String? { try? String(contentsOfFile: path(name), encoding: .utf8) }
    private func unsaved(_ window: TestWindow) -> [String] {
        (window.services?.id).map { UnsavedChangesManager.shared.unsavedDocuments(in: $0).map(\.content) } ?? []
    }

    /// A window in front, on a project or the welcome screen.
    private func open(_ project: String?) throws -> TestWindow {
        let window = TestWindow()
        windows.append(window)
        wait { window.services?.window != nil }
        settle(0.5)
        window.bringToFront()
        if let project {
            NotificationCenter.default.post(name: .openRecentProject, object: nil, userInfo: ["path": path(project)])
            wait { window.services?.conversation.projectRoot == self.path(project) }
            XCTAssertEqual(window.services?.conversation.projectRoot, path(project))
            settle(1)
        }
        return window
    }

    @discardableResult
    private func edit(_ window: TestWindow, _ name: String) throws -> DocumentModel {
        window.bringToFront()
        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": path(name)])
        let id = try XCTUnwrap(window.services?.id)
        wait { UnsavedChangesManager.shared.openDocuments(in: id)[self.path(name)] != nil }
        let document = try XCTUnwrap(UnsavedChangesManager.shared.openDocuments(in: id)[path(name)])
        document.content = "edited"
        settle(0.3)
        return document
    }

    private func settle(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            autoreleasepool {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                for window in windows { window.window.contentView?.layoutSubtreeIfNeeded() }
            }
        }
    }

    private func wait(until isDone: () -> Bool) {
        let end = Date().addingTimeInterval(15)
        while !isDone(), Date() < end { settle(0.1) }
    }
}
#endif
