import AcceptanceSupport
import BurinCore
import SwiftUI
import XCTest
@testable import BurinApp

/// What someone asks to open, in Finder, with a link or in Burin, opens in the
/// window it is for, with no empty window beside it, or a message says that it
/// did not.
@MainActor
final class OutsideRequestTests: XCTestCase {
    private var windows: [MountedEditorWindow] = []
    private var oldNotices: Set<UUID> = []
    private let gate = OpeningGate()
    private let openNew = ProjectWindows.shared.openNew
    private let prompt = HeldPrompt()
    private var folders: [URL] = []

    override func setUp() async throws {
        ProjectWindows.shared.isStarting = false
        ProjectWindows.shared.openNew = { [unowned self] in openEmpty() }
        oldNotices = Set(NotificationManager.shared.notifications.map(\.id))
    }

    override func tearDown() async throws {
        gate.letGo()
        ProjectWindows.shared.openNew = openNew
        _ = SystemIntegrationActionHandler.shared.takeWaiting()
        for window in windows.reversed() {
            window.services.documents.closeAll()
            window.close()
        }
        windows = []
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
    }

    // MARK: - Folders

    private var waysToAProject: [(name: String, open: (URL) -> Void)] {
        [
            ("Finder, the Dock or open -a", { BurinCodeApp.open($0) }),
            ("Open Worktree", { SystemIntegrationActionDispatcher.dispatch(.openProject(path: $0.path)) }),
            ("a handoff", { HandoffLaunchStore.shared.launch(HandoffEnvelope(
                summary: "Go on", sourceSessionID: "session", sourceAnchor: HandoffWorkspaceAnchor(primary: "/tmp"),
                targetAnchor: HandoffWorkspaceAnchor(primary: $0.path)
            )) })
        ]
    }

    func testAProjectOpensInItsWindowOrAnEmptyOneOrANewOne() throws {
        let one = try openWithUnsavedText()
        one.services.conversation.runtimeState.isProcessing = true
        defer { one.services.conversation.runtimeState.isProcessing = false }
        let question = LeaveProjectQuestion.ask
        defer { LeaveProjectQuestion.ask = question }
        LeaveProjectQuestion.ask = { files, _ in
            XCTFail("asked to leave the first project with \(files)")
            return .cancel
        }
        var expected = [one.directory]
        for way in waysToAProject {
            let (two, three) = (try makeFolder(), try makeFolder())
            way.open(two)
            expected.append(two)
            expectProjects(expected, front: two, "\(way.name): a second project")
            way.open(one.directory)
            expectProjects(expected, front: one.directory, "\(way.name): a project that is open")
            way.open(two)
            expectProjects(expected, front: two, "\(way.name): the second one again")
            openEmpty()
            way.open(three)
            expected.append(three)
            expectProjects(expected, front: three, "\(way.name): an empty window")
        }
        XCTAssertEqual(one.services.documents.all[one.path("notes.txt")]?.content, "edited")
        XCTAssertTrue(one.services.conversation.isProcessing, "its reply was stopped")
        one.services.documents.all[one.path("notes.txt")]?.discardEdits()
    }

    /// The new project stays "opening", so that no task starts. A file doesn't wait for that.
    func testAFileAndATaskOfAnotherProjectLeaveUnsavedTextAlone() throws {
        let one = try openWithUnsavedText()
        let question = LeaveProjectQuestion.ask
        defer { LeaveProjectQuestion.ask = question }
        LeaveProjectQuestion.ask = { files, _ in
            XCTFail("asked to leave the first project with \(files)")
            return .cancel
        }
        let requests: [(name: String, action: (String) -> SystemIntegrationAction)] = [
            ("a file", { .openFile(path: $0 + "/notes.txt", projectPath: $0) }),
            ("a Shortcuts task", { .runAgentTask(prompt: "Go", projectPath: $0, access: .readOnly) }),
            ("a task link", { .fillMessageBox(text: "Go", projectPath: $0) })
        ]
        var expected = [one.directory]
        for request in requests {
            let gate = OpeningGate()
            defer { gate.letGo() }
            ProjectWindows.shared.openNew = { [unowned self] in openEmpty(heldBy: gate) }
            let two = try makeFolder()
            try "text".write(to: two.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
            expected.append(two)
            let action = request.action(two.path)
            SystemIntegrationActionHandler.shared.handle(action)
            expectProjects(expected, front: two, request.name)
            let second = try XCTUnwrap(windows.last)
            let conversation = second.services.conversation
            if case .openFile = action {
                expect("notes.txt", in: second)
            } else {
                XCTAssertEqual(conversation.pendingSystemIntegrationAction?.action, action, request.name)
            }
            XCTAssertNil(one.services.conversation.pendingSystemIntegrationAction, request.name)
            XCTAssertEqual(one.fileSystem.rootPath, one.directory.path, request.name)
            XCTAssertEqual(one.services.documents.all[one.path("notes.txt")]?.content, "edited", request.name)
            conversation.pendingSystemIntegrationAction = nil
            conversation.deferredProjectPromptID = nil
        }
        one.services.documents.all[one.path("notes.txt")]?.discardEdits()
    }

    /// The window that started last took every folder, also once it was closed.
    func testAClosedWindowTakesNoFolder() throws {
        let (one, closed) = (try open(), try open())
        closed.closeKeepingViews()
        let three = try makeFolder()
        BurinCodeApp.open(three)
        expectProjects([one.directory, three], front: three, "after closing the newest window")
        XCTAssertEqual(closed.fileSystem.rootPath, closed.directory.path)
    }

    func testEachOpenWorktreeButtonOpensOneWindow() throws {
        AccessibilityProbe.enable()
        let one = try open()
        try git(["init", "--quiet"], in: one.directory)
        try git(["commit", "--quiet", "--allow-empty", "-m", "Start"], in: one.directory)
        var expected = [one.directory]
        func addWorktree() throws -> URL {
            let worktree = try makeFolder()
            try git(["worktree", "add", "--quiet", "--detach", worktree.path], in: one.directory)
            expected.append(worktree)
            return worktree
        }

        let listed = try addWorktree()
        let gitService = GitService()
        gitService.refresh(projectRoot: one.directory.path)
        try press(L10n.Worktrees.open, in: WorktreeManagerView(gitService: gitService))
        expectProjects(expected, front: listed, "the list of worktrees")

        let explored = try addWorktree()
        var trace = PipelineTrace()
        trace.workerUpdates = [PipelineTrace.WorkerUpdate(
            workerId: "worker", workerName: "worker", status: "completed", script: nil, artifactCount: nil,
            hasTranscript: nil, childRunId: nil, childRunPath: nil,
            metadata: ["execution": ["worktree_path": explored.path]]
        )]
        let root = one.directory.path
        try press(L10n.TaskWorktrees.openWorktree, in: DelegatedTaskExplorerView(
            runRecordPath: nil, projectRoot: root, liveTrace: trace
        ))
        expectProjects(expected, front: explored, "the list of tasks")

        let reviewed = try addWorktree()
        let task = try XCTUnwrap(HarnSessionInspector.delegatedTasks(from: trace, projectRoot: root).first)
        try press(L10n.DelegatedReview.openWorktree, in: DelegatedTaskReviewView(
            task: HarnDelegatedTask(
                workerId: task.workerId, workerName: task.workerName, task: task.task, status: task.status,
                parentStageId: nil, startedAt: nil, finishedAt: nil, runPath: nil, snapshotPath: nil,
                hasTranscript: false, artifactCount: 0,
                execution: HarnDelegatedTaskExecution(
                    adapter: "worktree", repoPath: root, worktreePath: reviewed.path, branch: nil, baseRef: nil, cleanup: nil
                ),
                artifacts: []
            ),
            projectRoot: root
        ))
        expectProjects(expected, front: reviewed, "a task's review")
    }

    func testTwoFoldersAtOnceGetAWindowEach() throws {
        let one = try open()
        var (two, three) = (try makeFolder(), try makeFolder())
        for folder in [two, three] { BurinCodeApp.open(folder) }
        expectProjects([one.directory, two, three], "beside a project")
        openEmpty()
        let all = [one.directory, two, three]
        (two, three) = (try makeFolder(), try makeFolder())
        for folder in [two, three] { BurinCodeApp.open(folder) }
        expectProjects(all + [two, three], "with an empty window")
    }

    func testFoldersWhileBurinStartsUseTheFirstWindowToo() throws {
        ProjectWindows.shared.isStarting = true
        let (one, two) = (try makeFolder(), try makeFolder())
        for folder in [one, two] { BurinCodeApp.open(folder) }
        let count = TestWait.steady("the number of windows", turns: 30) { windows.count }
        XCTAssertEqual(count, 0, "macOS makes the first window")
        openEmpty()
        expectProjects([one, two], "after the start")
    }

    /// Settings or another window of Burin's can be all that is open.
    func testFoldersWithNoProjectWindowOpenGetOneEach() throws {
        func closeAll() {
            for window in windows { window.closeKeepingViews() }
            XCTAssertTrue(ProjectWindows.shared.open.isEmpty)
        }
        _ = try open()
        closeAll()
        let one = try makeFolder()
        BurinCodeApp.open(one)
        expectProjects([one], front: one, "one folder")

        closeAll()
        let (two, three) = (try makeFolder(), try makeFolder())
        for folder in [two, three] { BurinCodeApp.open(folder) }
        expectProjects([two, three], "two folders")

        closeAll()
        let four = try makeFolder()
        SystemIntegrationActionHandler.shared.handle(.openProject(path: four.path))
        openEmpty()
        expectProjects([four], front: four, "macOS made a window by itself")
    }

    func testAFolderWhoseWindowNeverComesIsNamedAndCanBeOpenedAgain() throws {
        let one = try open()
        let patience = SystemIntegrationActionHandler.patience
        SystemIntegrationActionHandler.patience = .milliseconds(200)
        defer { SystemIntegrationActionHandler.patience = patience }
        let works = ProjectWindows.shared.openNew
        ProjectWindows.shared.openNew = {}
        let two = try makeFolder()
        BurinCodeApp.open(two)
        XCTAssertTrue(one.wait { isNamed(two.lastPathComponent) })
        XCTAssertEqual(SystemIntegrationActionHandler.shared.takeWaiting(), [])

        ProjectWindows.shared.openNew = works
        SystemIntegrationActionHandler.patience = patience
        BurinCodeApp.open(two)
        expectProjects([one.directory, two], front: two, "the second try")
    }

    func testAFolderThatAsksForTrustOpensWhileItAsks() throws {
        let one = try open()
        let two = try makeFolder()
        prompt.isUsed = true
        BurinCodeApp.open(two)
        expectProjects([one.directory, two], front: two, "while it asks")
        XCTAssertEqual(prompt.roots, [two.path])
        prompt.answers.forEach { $0(nil) }
        expectProjects([one.directory, two], front: two, "after the answer")
    }

    /// Its own folder has no window, and is no project.
    func testAFileOpensInTheWindowWhoseProjectHoldsIt() throws {
        let one = try open()
        let two = try open()
        let folder = one.directory.appendingPathComponent("deep/inside")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("far.txt")
        try "text".write(to: file, atomically: true, encoding: .utf8)
        BurinCodeApp.open(file)
        expect("far.txt", in: one)
        expectProjects([one.directory, two.directory], front: one.directory, "a file")
    }

    /// The window in front has a project the file is not part of.
    func testAFileWithoutAProjectOpensInAWindowWithoutOne() throws {
        let one = try open()
        let folder = try makeFolder()
        for name in ["first.txt", "second.txt"] {
            let file = folder.appendingPathComponent(name)
            try "text".write(to: file, atomically: true, encoding: .utf8)
            SystemIntegrationActionHandler.shared.handle(.openFile(path: file.path, projectPath: nil))
            TestWait.until("a window for \(name)") { windows.count == 2 }
            let window = try XCTUnwrap(windows.last)
            expect(name, in: window)
            XCTAssertTrue(window.wait { window.services.conversation.activeFilePath == file.path }, "\(name) is not shown")
            XCTAssertNil(window.fileSystem.rootPath, "its folder became the project")
        }
        XCTAssertEqual(TestWait.steady("the windows", turns: 30) { windows.count }, 2)
        XCTAssertFalse(one.services.documents.all.keys.contains { $0.hasPrefix(folder.path) })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["first.txt", "second.txt"])
    }

    // MARK: - Files

    func testAFileOpensInTheWindowThatHasItsProject() throws {
        let (one, two) = (try open(), try open())
        ask("notes.txt", of: one)
        expect("notes.txt", in: one)
        XCTAssertEqual(two.fileSystem.rootPath, two.directory.path, "the project in front was replaced")
        expectProjects([one.directory, two.directory], front: one.directory, "a file of the one behind")
    }

    func testAFileLinkOpensOnlyAFileOfAnOpenProject() throws {
        /// The link also says that the file's own folder is a project.
        func follow(_ link: String, to path: String) throws {
            var link = try XCTUnwrap(URLComponents(string: link))
            link.queryItems = [URLQueryItem(name: "path", value: path), URLQueryItem(name: "project", value: folders.first?.path)]
            BurinCodeApp.handleIncomingURL(try XCTUnwrap(link.url))
        }
        let outside = try makeFolder()
        let (one, two) = (try open(), try open())
        two.bringToFront()
        try FileManager.default.createSymbolicLink(atPath: two.path("linked"), withDestinationPath: outside.path)
        for (number, link) in ["burin://file", "burin://open-file", "burin://assistive/open-file"].enumerated() {
            let (plain, linked) = ("plain\(number).txt", "linked\(number).txt")
            for name in [plain, linked] {
                try "text".write(to: outside.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
            try follow(link, to: outside.appendingPathComponent(plain).path)
            try follow(link, to: two.path("linked/" + linked))
            expectProjects([one.directory, two.directory], front: two.directory, link)
            for name in [plain, linked] {
                XCTAssertTrue(isNamed(name), "\(link): no message names \(name)")
                XCTAssertFalse(windows.contains { $0.services.documents.all.keys.contains { $0.hasSuffix(name) } }, "\(link) opened \(name)")
            }
        }
        try follow("burin://file", to: one.path("notes.txt"))
        expect("notes.txt", in: one)
        expectProjects([one.directory, two.directory], front: one.directory, "a file of the one behind")
    }

    func testAClosedWindowTakesNoRequestAndNoCommand() throws {
        let (one, two) = (try open(), try open())
        two.closeKeepingViews()
        XCTAssertNil(two.services.window)
        ask("notes.txt", of: two)
        expectProjects([one.directory, two.directory], front: two.directory, "its project again")
        expect("notes.txt", in: try XCTUnwrap(windows.last))
        XCTAssertNil(two.services.documents.all[two.path("notes.txt")], "it opened in the closed window")

        one.bringToFront()
        NotificationCenter.default.post(name: .newFile, object: nil)
        XCTAssertTrue(one.wait { one.services.documents.all.values.contains(where: \.isUntitledDraft) })
        XCTAssertFalse(two.services.documents.all.values.contains(where: \.isUntitledDraft), "New File acted in the closed window")
        one.services.documents.all.values.forEach { $0.discardEdits() }
    }

    func testSeveralFilesAllOpenWhenTheirProjectIsReady() throws {
        let window = try open(isHeld: true)
        for name in ["notes.txt", "more.txt"] { ask(name, of: window) }
        XCTAssertEqual(window.services.documents.all.count, 0)
        gate.letGo()
        for name in ["notes.txt", "more.txt"] { expect(name, in: window) }
    }

    func testARequestKeepsWaitingWhileAnotherProjectIsAskedFor() throws {
        let one = try open(isHeld: true)
        ask("notes.txt", of: one)
        let question = LeaveProjectQuestion.ask
        defer { LeaveProjectQuestion.ask = question }
        LeaveProjectQuestion.ask = { _, _ in
            XCTFail("asked to leave the project that is opening")
            return .cancel
        }
        let two = try makeFolder()
        BurinCodeApp.open(two)
        expectProjects([one.directory, two], front: two, "while the first is opening")
        gate.letGo()
        expect("notes.txt", in: one)
    }

    func testARequestOfAClosingWindowGoesToTheOtherOneWithItsProject() throws {
        let one = try open()
        let two = try open(beside: one, isHeld: true)
        ask("notes.txt", of: two)
        XCTAssertNotNil(two.services.conversation.pendingSystemIntegrationAction)
        two.closeKeepingViews()
        expect("notes.txt", in: one)
        XCTAssertFalse(isNamed("notes.txt"))
    }

    func testARequestThatEndsWithItsWindowIsNamed() throws {
        let window = try open(isHeld: true)
        for name in ["notes.txt", "more.txt"] { ask(name, of: window) }
        window.closeKeepingViews()
        XCTAssertTrue(isNamed("notes.txt"))
        XCTAssertTrue(isNamed("more.txt"))
    }

    func testARequestThatEndsWithItsProjectIsNamed() throws {
        let next = try makeFolder()
        let window = try open(isHeld: true)
        for name in ["notes.txt", "more.txt"] { ask(name, of: window) }
        XCTAssertTrue(window.fileSystem.openFolder(at: next.path))
        window.wait { isNamed("more.txt") }
        XCTAssertTrue(isNamed("notes.txt"))
        XCTAssertTrue(isNamed("more.txt"))
    }

    /// The window is there before it can open anything.
    func testARequestWaitsForAWindowThatIsStarting() throws {
        let window = try MountedEditorWindow(files: ["notes.txt": "text"])
        windows.append(window)
        ask("notes.txt", of: window)
        expect("notes.txt", in: window)
    }

    // MARK: -

    private func openWithUnsavedText() throws -> MountedEditorWindow {
        let window = try open()
        window.open("notes.txt")
        window.services.documents.all[window.path("notes.txt")]?.change(to: "edited", basedOn: "text")
        return window
    }

    /// A held project stays "opening" until the gate lets it go on.
    private func folder(heldBy gate: OpeningGate?) -> FileSystemModel {
        FileSystemModel(preferredLandingScanner: { _ in
            gate?.pass()
            return nil
        })
    }

    private func open(beside other: MountedEditorWindow? = nil, isHeld: Bool = false) throws -> MountedEditorWindow {
        let window = try MountedEditorWindow(
            files: other == nil ? ["notes.txt": "text", "more.txt": "text"] : [:], beside: other, fileSystem: folder(heldBy: isHeld ? gate : nil)
        )
        windows.append(window)
        XCTAssertTrue(window.wait(60) {
            window.services.conversation.projectRoot == window.directory.path
                && (isHeld ? gate.isWaiting : window.services.conversation.openingWorkspace == nil)
        }, "the project never opened")
        return window
    }

    /// As macOS makes one, with the start page.
    private func openEmpty(heldBy gate: OpeningGate? = nil) {
        let files = prompt.isUsed
            ? FileSystemModel(workspaceTrustPrompt: prompt, firstRunHost: FirstRunHost(
                hostedCredential: { false }, destinationSaved: { false }, saveDestination: { _ in }
            ))
            : gate == nil ? FileSystemModel() : folder(heldBy: gate)
        XCTAssertNoThrow(windows.append(try MountedEditorWindow(opensProject: false, fileSystem: files)))
    }

    /// Presses the first button with this name in a window of its own.
    private func press(_ label: String, in view: some View, line: UInt = #line) throws {
        let window = FrontWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: view)
        window.contentView = content
        // A list makes its rows only in a window that was shown.
        window.takePresses()
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        // A list is a table of its own, which the content does not name as its child.
        func button() -> NSAccessibilityProtocol? {
            content.layoutSubtreeIfNeeded()
            for case let table as NSTableView in views(in: content) {
                for row in 0..<table.numberOfRows { _ = table.view(atColumn: 0, row: row, makeIfNecessary: true) }
            }
            return views(in: content).compactMap { AccessibilityProbe.elements(label, in: $0).first }.first
        }
        TestWait.until("the button \(label)", line: line) { button() != nil }
        let shown = views(in: content).map { "\(type(of: $0)): \(AccessibilityProbe.texts(in: $0, inside: .infinite))" }
        XCTAssertTrue(try XCTUnwrap(button(), "it shows \(shown)", line: line).accessibilityPerformPress(), label, line: line)
    }

    private func git(_ arguments: [String], in folder: URL) throws {
        let result = try SubprocessDrain.run(
            executable: "/usr/bin/git",
            arguments: ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + arguments,
            currentDirectory: folder.path, environment: [:], timeout: 30, drainQueueLabel: "burin.test.worktree"
        )
        XCTAssertEqual(result.exitCode, 0, result.stderr)
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Folder-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        return folder
    }

    /// Every window shows one of these projects, and none is empty or too many.
    private func expectProjects(_ expected: [URL], front: URL? = nil, _ when: String, line: UInt = #line) {
        func shown() -> [String] {
            for window in windows { window.hosting.layoutSubtreeIfNeeded() }
            return ProjectWindows.shared.open.map { $0.conversation.projectRoot }.sorted()
        }
        let paths = expected.map(\.path).sorted()
        TestWait.until("the projects, \(when)", line: line, lastSeen: "\(shown())") { shown() == paths }
        // One too many could still come.
        XCTAssertEqual(TestWait.steady("the windows", turns: 30) { shown() }, paths, when, line: line)
        guard let front else { return }
        let inFront = ProjectWindows.shared.open.first { $0.window === ProjectWindows.shared.front }
        XCTAssertEqual(inFront?.conversation.projectRoot, front.path, "\(when): in front", line: line)
    }

    private func ask(_ name: String, of window: MountedEditorWindow) {
        SystemIntegrationActionHandler.shared.handle(.openFile(path: window.path(name), projectPath: window.directory.path))
    }

    private func expect(_ name: String, in window: MountedEditorWindow, line: UInt = #line) {
        let isOpen = window.wait(60) { window.services.documents.all.keys.contains { $0.hasSuffix("/" + name) } }
        XCTAssertTrue(isOpen, "\(name) did not open", line: line)
    }

    private func isNamed(_ name: String) -> Bool {
        NotificationManager.shared.notifications.contains { !oldNotices.contains($0.id) && $0.message == "\(name) was not opened" }
    }
}

/// Keeps the trust question open until the test answers it.
@MainActor
private final class HeldPrompt: WorkspaceTrustPrompting {
    var isUsed = false
    private(set) var roots: [String] = []
    private(set) var answers: [@MainActor (FirstRunSetupOption?) -> Void] = []

    func presentFirstRunSetup(
        projectRoot: String, card: FirstRunSetupCard, answer: @escaping @MainActor (FirstRunSetupOption?) -> Void
    ) {
        roots.append(projectRoot)
        answers.append(answer)
    }
}
