import AcceptanceSupport
import BurinCore
import SwiftUI
import XCTest
@testable import BurinApp

/// No project goes away with unsaved work, or a reply being written, unasked:
/// not when another replaces it, when its window closes, or when Burin quits.
///
/// The tests are synchronous: opening a project needs main-actor tasks to run,
/// and none can while an `async` test pumps the run loop.
@MainActor
final class UnsavedWorkTests: XCTestCase {
    private final class DockableWindow: NSWindow {
        var isInDock = false
        override var isMiniaturized: Bool { isInDock }
    }

    @MainActor
    private final class TestWindow {
        let window: DockableWindow
        let services = EditorServices()
        let files = FileSystemModel()

        init() {
            window = DockableWindow(
                contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: EditorView(
                launchOptions: FirstRunLaunchOptions(arguments: []), services: self.services,
                fileSystem: self.files
            ))
            window.contentView?.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        }
    }

    /// Holds a project while it opens, until the test lets it go on.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var waits = false
        private var isOpen = false
        var isWaiting: Bool { lock.withLock { waits } }
        func letGo() { lock.withLock { isOpen = true } }
        func pass() async {
            lock.withLock { waits = true }
            while !lock.withLock({ isOpen }) { try? await Task.sleep(for: .milliseconds(10)) }
        }
    }

    private var windows: [TestWindow] = []
    private var directory: URL!
    private var asked: [(files: [String], stopsReply: Bool)] = []
    private var answer = LeaveProjectQuestion.Answer.cancel
    private let ask = LeaveProjectQuestion.ask

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UnsavedWork-\(UUID().uuidString)").resolvingSymlinksInPath()
        for name in ["one", "two", "three"] {
            let project = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            for file in ["notes.txt", "more.txt"] {
                try "saved".write(to: project.appendingPathComponent(file), atomically: true, encoding: .utf8)
            }
        }
        LeaveProjectQuestion.ask = { [unowned self] files, stopsReply in
            asked.append((files, stopsReply))
            return answer
        }
    }

    override func tearDown() async throws {
        LeaveProjectQuestion.ask = ask
        for window in windows {
            window.window.close()
            window.window.contentView = nil
            window.services.documents.closeAll()
        }
        windows = []
        UserDefaults.standard.set(false, forKey: SettingsRegistry.agentModeEnabled.key)
        try? FileManager.default.removeItem(at: directory)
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
        XCTAssertEqual(window.services.conversation.projectRoot, path("one"))
        XCTAssertEqual(unsaved(window), ["edited"])

        answer = .save
        openTwo()
        wait { window.services.conversation.projectRoot == self.path("two") }
        XCTAssertEqual(text("one/notes.txt"), "edited")
        XCTAssertEqual(window.services.conversation.projectRoot, path("two"))
        XCTAssertEqual(asked.count, 2)
    }

    func testSwitchingProjectsInAgentModeAsksToo() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        UserDefaults.standard.set(true, forKey: SettingsRegistry.agentModeEnabled.key)
        NotificationCenter.default.post(name: .toggleAgentMode, object: nil)
        settle(0.5)
        func openTwo() { _ = SystemIntegrationActionHandler.shared.handle(.openProject(path: path("two"))) }

        openTwo()
        settle(1)
        XCTAssertEqual(asked.map(\.files), [["notes.txt"]])
        XCTAssertEqual(window.services.conversation.projectRoot, path("one"))
        XCTAssertEqual(unsaved(window), ["edited"])

        answer = .discard
        openTwo()
        wait { window.services.conversation.projectRoot == self.path("two") }
        XCTAssertEqual(window.services.conversation.projectRoot, path("two"))
        wait { unsaved(window).isEmpty }
        XCTAssertEqual(unsaved(window), [], "quitting would ask again")
        XCTAssertEqual(text("one/notes.txt"), "saved")
    }

    func testStayingKeepsTheWorktreeThatIsOpen() {
        let files = FileSystemModel()
        XCTAssertTrue(files.openFolder(at: path("one")))
        files.mayLeaveProject = { _ in false }
        XCTAssertEqual(files.reanchorWorkspace(to: path("two"), keepsReply: false), .cancelled)
        XCTAssertEqual(files.rootPath, path("one"))
        XCTAssertEqual(files.workspace?.primary.path, path("one"))
        files.mayLeaveProject = { _ in true }
        XCTAssertEqual(files.reanchorWorkspace(to: path("two"), keepsReply: false), .reanchored)
    }

    func testAReplyThatGoesOnInTheOtherWorktreeIsNotAskedAbout() throws {
        let window = try open("one")
        let conversation = window.services.conversation
        conversation.runtimeState.isProcessing = true
        defer { conversation.runtimeState.isProcessing = false }
        XCTAssertEqual(window.files.reanchorWorkspace(to: path("two"), keepsReply: true), .reanchored)
        _ = conversation.reanchorWorkspace(path: path("two"), carryConversation: true, compactTranscript: false)
        wait { conversation.chatHistory.isFor(self.path("two")) }
        settle(2)
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(conversation.projectRoot, path("two"))
        XCTAssertTrue(conversation.isProcessing, "the reply stopped unasked")
    }

    func testAFileThatCannotBeSavedKeepsTheProjectOpen() throws {
        let window = try open("one")
        let document = try edit(window, "one/notes.txt")
        // A folder in the file's place cannot be written over.
        document.stopWatching()
        try FileManager.default.removeItem(atPath: path("one/notes.txt"))
        try FileManager.default.createDirectory(atPath: path("one/notes.txt/inside"), withIntermediateDirectories: true)
        answer = .save
        NotificationCenter.default.post(name: .openRecentProject, object: nil, userInfo: ["path": path("two")])
        settle(1)
        XCTAssertEqual(window.services.conversation.projectRoot, path("one"))
        XCTAssertEqual(unsaved(window), ["edited"])
    }

    func testAReplyBeingWrittenIsNotStoppedUnasked() throws {
        let window = try open("one")
        window.services.conversation.runtimeState.isProcessing = true
        answer = .cancel
        NotificationCenter.default.post(name: .openRecentProject, object: nil, userInfo: ["path": path("two")])
        settle(1)
        XCTAssertEqual(asked.map(\.stopsReply), [true])
        XCTAssertEqual(window.services.conversation.projectRoot, path("one"))
        XCTAssertEqual(window.services.conversation.isProcessing, true)
        window.services.conversation.runtimeState.isProcessing = false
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
        XCTAssertEqual(window.services.mayCloseWindow(), false)
        XCTAssertEqual(unsaved(window), ["edited"])

        let chosen = directory.appendingPathComponent("chosen.txt")
        LeaveProjectQuestion.chooseLocation = { _ in chosen }
        XCTAssertEqual(window.services.mayCloseWindow(), true)
        XCTAssertEqual(text("chosen.txt"), "edited")
    }

    func testADraftSavedBeforeTheSecondIsCancelledHasItsNewNameEverywhere() throws {
        let window = try open("one")
        let other = try open("one")
        func drafts() -> [DocumentModel] { window.services.documents.all.values.filter(\.isUntitledDraft) }
        NotificationCenter.default.post(name: .newFile, object: nil)
        wait { !drafts().isEmpty && other.services.documents.all.values.contains(where: \.isUntitledDraft) }
        let first = try XCTUnwrap(drafts().first)
        first.change(to: "draft one", basedOn: first.content)
        let untitled = first.filePath
        // The other window shows the first draft too, besides one of its own.
        try openFile("one/" + first.fileName, in: other)
        XCTAssertTrue(other.services.documents.all[untitled] === first)
        let second = try XCTUnwrap(other.services.documents.all.values.first { $0.isUntitledDraft && $0 !== first })
        second.change(to: "draft two", basedOn: second.content)

        let choose = LeaveProjectQuestion.chooseLocation
        defer { LeaveProjectQuestion.chooseLocation = choose }
        let chosen = path("one/chosen.txt")
        LeaveProjectQuestion.chooseLocation = { $0 === first ? URL(fileURLWithPath: chosen) : nil }
        answer = .save
        XCTAssertEqual(UnsavedChangesManager.shared.promptForUnsavedChanges(), .terminateCancel)

        for window in [window, other] {
            XCTAssertNil(window.services.documents.all[untitled])
            XCTAssertTrue(window.services.documents.all[chosen] === first)
        }
        XCTAssertEqual(first.filePath, chosen)
        XCTAssertEqual(text("one/chosen.txt"), "draft one")
        XCTAssertEqual(second.content, "draft two")
        let saved = WorkspaceStateManager.shared.load(for: Workspace(primaryPath: path("one")))?.openTabPaths ?? []
        XCTAssertTrue(saved.contains(chosen), "\(saved)")
        XCTAssertFalse(saved.contains(untitled))

        answer = .discard
        other.window.performClose(nil)
        for project in ["two", "one"] {
            XCTAssertTrue(window.files.openFolder(at: path(project)))
            wait { window.services.conversation.projectRoot == self.path(project) }
        }
        wait { window.services.documents.all[chosen] != nil }
        XCTAssertNotNil(window.services.documents.all[chosen], "its tab comes back")
    }

    func testQuittingAsksOnceForEveryWindow() throws {
        let one = try open("one")
        try edit(one, "one/notes.txt")
        let two = try open("two")
        try edit(two, "two/notes.txt")
        one.window.isInDock = true
        two.services.conversation.runtimeState.isProcessing = true
        defer { two.services.conversation.runtimeState.isProcessing = false }

        answer = .cancel
        XCTAssertEqual(UnsavedChangesManager.shared.promptForUnsavedChanges(), .terminateCancel)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.stopsReply, true)
        XCTAssertEqual(unsaved(one) + unsaved(two), ["edited", "edited"])

        // One file that cannot be written stops the quit; the other is saved.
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

    func testQuittingNamesTheFilesOfEveryProject() throws {
        try edit(open("one"), "one/notes.txt")
        let two = try open("two")
        try edit(two, "two/notes.txt")
        try openFile("two/more.txt", in: two)

        XCTAssertEqual(UnsavedChangesManager.shared.promptForUnsavedChanges(), .terminateCancel)
        XCTAssertEqual(asked.map(\.files), [["one/notes.txt", "two/notes.txt"]])
        answer = .save
        XCTAssertEqual(UnsavedChangesManager.shared.promptForUnsavedChanges(), .terminateNow)
        XCTAssertEqual(text("one/notes.txt"), "edited")
        XCTAssertEqual(text("two/notes.txt"), "edited")
    }

    func testAFileInTwoWindowsIsAskedAboutWithTheLastOne() throws {
        let first = try open("one")
        let document = try edit(first, "one/notes.txt")
        let last = try open("one")
        XCTAssertTrue(try openFile("one/notes.txt", in: last) === document)
        XCTAssertEqual(UnsavedChangesManager.shared.promptForUnsavedChanges(), .terminateCancel)
        XCTAssertEqual(asked.map(\.files), [["notes.txt"]], "quitting asks about each file once")

        first.window.standardWindowButton(.closeButton)?.performClick(nil)
        settle(0.5)
        XCTAssertEqual(asked.count, 1, "the other window still has the file")
        XCTAssertEqual(unsaved(last), ["edited"])
        XCTAssertFalse(last.services.mayLeaveProject())
        XCTAssertEqual(asked.count, 2)
    }

    /// A name taken in one window is taken in the other, or New File would show
    /// the first window's draft in both.
    func testANewFileInEachWindowIsItsOwn() throws {
        let both = [try open("one"), try open("one")]
        func drafts() -> [[DocumentModel]] { both.map { $0.services.documents.all.values.filter(\.isUntitledDraft) } }
        NotificationCenter.default.post(name: .newFile, object: nil)
        wait { drafts().allSatisfy { !$0.isEmpty } }
        XCTAssertEqual(drafts().map(\.count), [1, 1])
        XCTAssertFalse(drafts()[0].first === drafts()[1].first)
    }

    func testAProjectThatFinishesOpeningLateLeavesTheNextOnesTabsAlone() throws {
        for name in ["two", "three"] {
            var tabs = WorkspaceState.empty
            tabs.openTabPaths = [path(name + "/notes.txt")]
            WorkspaceStateManager.shared.saveImmediately(state: tabs, for: Workspace(primaryPath: path(name)))
        }
        let window = try open("one")
        // Kept here, so that the window opens this one.
        let (gate, slow) = (Gate(), ProjectServices.at(path("two")))
        defer { withExtendedLifetime(slow) {} }
        let sweep = slow.chatHistory.retentionSweeper
        slow.chatHistory.retentionSweeper = { root in
            await gate.pass()
            return try await sweep(root)
        }
        XCTAssertTrue(window.files.openFolder(at: path("two")))
        wait { gate.isWaiting }
        XCTAssertTrue(window.files.openFolder(at: path("three")))
        wait { window.services.documents.all[self.path("three/notes.txt")] != nil }
        gate.letGo()
        settle(1)

        try openFile("three/more.txt", in: window)
        XCTAssertEqual(Set(window.services.documents.all.keys), [path("three/notes.txt"), path("three/more.txt")])
        XCTAssertTrue(window.files.openFolder(at: path("one")))
        wait { window.services.conversation.projectRoot == self.path("one") }
        settle(2)
        let saved = WorkspaceStateManager.shared.load(for: Workspace(primaryPath: path("three")))?.openTabPaths ?? []
        XCTAssertEqual(Set(saved), [path("three/notes.txt"), path("three/more.txt")])
    }

    /// The second project once took over the place where the first loads its
    /// chats. The first then stayed "opening" for good, with every file asked of it.
    func testAProjectFinishesOpeningWhileAnotherWindowOpensItsOwn() throws {
        let (gate, slow) = (Gate(), ProjectServices.at(path("one")))
        let sweep = slow.chatHistory.retentionSweeper
        slow.chatHistory.retentionSweeper = { root in
            await gate.pass()
            return try await sweep(root)
        }
        let first = try open("one")
        wait { gate.isWaiting }
        let request = ask(for: "one/more.txt", in: "one")
        XCTAssertFalse(request.follow(in: first), "the project was open already")

        let second = try open("two")
        wait(turns: 300) { second.services.conversation.openingWorkspace == nil }
        XCTAssertNil(second.services.conversation.openingWorkspace)
        gate.letGo()
        wait(turns: 300) { request.follow(in: first) }
        XCTAssertNil(first.services.conversation.openingWorkspace, "the project never finished opening")
        XCTAssertTrue(request.follow(in: first), request.report)
    }

    func testAFileThatWaitsForItsProjectIsExplained() throws {
        let patience = SystemIntegrationActionHandler.patience
        SystemIntegrationActionHandler.patience = .milliseconds(200)
        defer { SystemIntegrationActionHandler.patience = patience }
        let (gate, slow) = (Gate(), ProjectServices.at(path("one")))
        let sweep = slow.chatHistory.retentionSweeper
        slow.chatHistory.retentionSweeper = { root in
            await gate.pass()
            return try await sweep(root)
        }
        let window = try open("one")
        let request = ask(for: "one/more.txt", in: "one")
        func isSaid() -> Bool {
            NotificationManager.shared.notifications.contains {
                $0.message == "The project is still opening" && $0.detail == "more.txt opens when it is ready."
            }
        }
        wait(turns: 300) { isSaid() }
        XCTAssertTrue(isSaid())
        XCTAssertFalse(request.follow(in: window))
        gate.letGo()
        wait(turns: 300) { request.follow(in: window) }
        XCTAssertTrue(request.follow(in: window), request.report)
    }

    // MARK: - Closing

    /// The question opens under the pointer, which then leaves the editor. An
    /// owner that can't take that event ended the question, and Burin with it.
    func testEveryPointerAreaTakesItsEvents() throws {
        let window = try open("one")
        try openFile("one/notes.txt", in: window)
        func areas(_ view: NSView) -> [NSTrackingArea] { view.trackingAreas + view.subviews.flatMap(areas) }
        func owners() -> [(NSObject, NSTrackingArea.Options)] {
            areas(window.window.contentView?.superview ?? NSView()).compactMap { area in
                (area.owner as? NSObject).map { ($0, area.options) }
            }
        }
        wait { owners().contains { $0.0 is HoverEvalController } }

        for (owner, options) in owners() {
            var selectors: [Selector] = []
            if options.contains(.mouseEnteredAndExited) {
                selectors += [#selector(NSResponder.mouseEntered(with:)), #selector(NSResponder.mouseExited(with:))]
            }
            if options.contains(.mouseMoved) { selectors.append(#selector(NSResponder.mouseMoved(with:))) }
            if options.contains(.cursorUpdate) { selectors.append(#selector(NSResponder.cursorUpdate(with:))) }
            for selector in selectors { XCTAssertTrue(owner.responds(to: selector), "\(type(of: owner)) \(selector)") }
        }

        let hover = try XCTUnwrap(owners().first { $0.0 is HoverEvalController }?.0 as? NSResponder)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            let number = window.window.windowNumber
            return try XCTUnwrap(type == .mouseMoved
                ? .mouseEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: number,
                    context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
                : .enterExitEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: number,
                    context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        }
        hover.mouseEntered(with: try event(.mouseEntered))
        hover.mouseMoved(with: try event(.mouseMoved))
        hover.mouseExited(with: try event(.mouseExited))
    }

    func testTheCloseButtonAsksAboutUnsavedWork() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        let button = try XCTUnwrap(window.window.standardWindowButton(.closeButton))

        answer = .cancel
        button.performClick(nil)
        settle(0.5)
        XCTAssertTrue(window.services.documents.isInWindow)
        // Command-W and the Close menu item.
        window.window.performClose(nil)
        settle(0.5)
        XCTAssertTrue(window.services.documents.isInWindow)
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(unsaved(window), ["edited"])

        answer = .discard
        button.performClick(nil)
        settle(0.5)
        XCTAssertFalse(window.services.documents.isInWindow)
        XCTAssertEqual(asked.count, 3)
        XCTAssertFalse(UnsavedChangesManager.shared.hasUnsavedChanges, "quitting would ask again")
        XCTAssertEqual(text("one/notes.txt"), "saved")
    }

    func testAReplyStopsWithItsWindowOnlyAfterTheAnswer() throws {
        let window = try open("one")
        let conversation = window.services.conversation
        let reply = Task<Void, Never> { while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) } }
        conversation.agentTask = reply
        conversation.runtimeState.isProcessing = true
        // Set only once the message field was shown, which a reply doesn't need.
        conversation.sessionInputs.onWindowClose = nil

        window.window.performClose(nil)
        settle(0.5)
        XCTAssertEqual(asked.map(\.stopsReply), [true])
        XCTAssertFalse(reply.isCancelled)
        XCTAssertTrue(conversation.isProcessing)

        answer = .discard
        window.window.performClose(nil)
        settle(0.5)
        XCTAssertTrue(reply.isCancelled)
        XCTAssertFalse(conversation.isProcessing)
    }

    /// Something other than the close button closed the window.
    func testEditsNobodyWasAskedAboutStillCountWhenBurinQuits() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        try openFile("one/more.txt", in: window)
        window.window.close()
        settle(1)
        XCTAssertEqual(UnsavedChangesManager.shared.unsavedDocuments.map(\.doc.content), ["edited"])
        XCTAssertNil(OpenDocuments.document(at: path("one/more.txt")), "its saved files are no longer open")
    }

    private func path(_ name: String) -> String { directory.appendingPathComponent(name).path }
    private func text(_ name: String) -> String? { try? String(contentsOfFile: path(name), encoding: .utf8) }
    private func unsaved(_ window: TestWindow) -> [String] {
        window.services.documents.all.values.filter(\.hasUnsavedChanges).map(\.content)
    }

    private func open(_ project: String) throws -> TestWindow {
        // A window takes requests from outside once it has started. Wait for
        // that: a slow one would do so after the next, and get its files.
        SystemIntegrationActionHandler.shared.unregister()
        let window = TestWindow()
        windows.append(window)
        wait { SystemIntegrationActionHandler.shared.handle(.openProject(path: self.path(project))) }
        XCTAssertNotNil(window.services.window)
        wait { window.services.conversation.projectRoot == self.path(project) }
        XCTAssertEqual(window.services.conversation.projectRoot, path(project))
        settle(1)
        return window
    }

    @discardableResult
    private func edit(_ window: TestWindow, _ name: String) throws -> DocumentModel {
        let document = try openFile(name, in: window)
        document.change(to: "edited", basedOn: document.content)
        settle(0.3)
        return document
    }

    /// Only the window opened last is asked, so the file opens in no other.
    @discardableResult
    private func openFile(_ name: String, in window: TestWindow) throws -> DocumentModel {
        XCTAssertTrue(window === windows.last)
        let request = ask(for: name, in: String(name.prefix { $0 != "/" }))
        wait { request.follow(in: window) }
        if window.services.documents.all[path(name)] == nil {
            // Slow or lost? A slow one still opens the file.
            request.note("the limit was reached")
            wait(turns: 600) { request.follow(in: window) }
            XCTFail("\(name) did not open in time. \(request.report)")
        }
        return try XCTUnwrap(window.services.documents.all[path(name)])
    }

    /// Asks for a file as Finder does.
    private func ask(for name: String, in project: String) -> FileRequest {
        let request = FileRequest(file: path(name), windows: windows)
        let action = SystemIntegrationAction.openFile(path: path(name), projectPath: path(project))
        request.note(SystemIntegrationActionHandler.shared.handle(action) ? "a window took the request" : "no window took the request")
        return request
    }

    /// What became of a request to open a file, for when it doesn't open.
    @MainActor
    private final class FileRequest {
        private let file: String
        private let windows: [TestWindow]
        private let start = Date()
        private let startCPU = clock()
        private let oldNotices = Set(NotificationManager.shared.notifications.map(\.id))
        private var turns = 0
        private var steps: [String] = []
        private var last = ""

        init(file: String, windows: [TestWindow]) {
            self.file = file
            self.windows = windows
        }

        /// True once the window has the file. Notes each change on the way.
        func follow(in window: TestWindow) -> Bool {
            turns += 1
            let isOpen = window.services.documents.all[file] != nil
            note(isOpen ? "the file opened" : whereItIs)
            return isOpen
        }

        private var whereItIs: String {
            if let index = windows.firstIndex(where: { $0.services.conversation.pendingSystemIntegrationAction != nil }) {
                let conversation = windows[index].services.conversation
                return "window \(index + 1) holds it until its project is open (still opening: "
                    + "\(conversation.openingWorkspace != nil), project: \(conversation.projectRoot), "
                    + "chats loaded: \(conversation.chatHistory.isLoaded))"
            }
            let notices = NotificationManager.shared.notifications.filter { !oldNotices.contains($0.id) }
            if let notice = notices.last(where: { $0.message.hasPrefix("Could not open") }) {
                return "opening failed: \(notice.message), \(notice.detail ?? "")"
            }
            return "no window has the request, and the file is not open"
        }

        func note(_ step: String) {
            guard step != last else { return }
            last = step
            let cpu = Double(clock() - startCPU) / Double(CLOCKS_PER_SEC)
            steps.append(String(format: "after %.1f s, %.1f s of CPU and %d turns: ", -start.timeIntervalSinceNow, cpu, turns) + step)
        }

        var report: String {
            note("the end")
            return steps.joined(separator: "; ")
        }
    }

    private func settle(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            autoreleasepool {
                TestWait.oneTurn()
                for window in windows { window.window.contentView?.layoutSubtreeIfNeeded() }
            }
        }
    }

    /// The app says when it is done. The limit only ends a hang. It counts the
    /// turns the app got, not time: a busy machine can pause it for minutes.
    private func wait(turns: Int = 3000, until isDone: () -> Bool) {
        for _ in 0..<turns where !isDone() { settle(0.1) }
    }
}
