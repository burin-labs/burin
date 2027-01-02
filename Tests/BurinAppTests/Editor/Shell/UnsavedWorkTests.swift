import AcceptanceSupport
import BurinCore
import LSPClient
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
        /// A question or a request from outside brings its window forward. A test's stays off the screen.
        override func makeKeyAndOrderFront(_ sender: Any?) {}
    }

    @MainActor
    private final class TestWindow {
        let window: DockableWindow
        let services = EditorServices()
        let files = FileSystemModel(preferredLandingScanner: { root in
            UnsavedWorkTests.gates.withLock { $0[root] }?.pass()
            return nil
        })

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

    private var windows: [TestWindow] = []
    /// A project without saved tabs is open once Burin has looked for a file to
    /// show first. A gate here holds that search.
    nonisolated private static let gates = MutexBox<[String: OpeningGate]>(initialState: [:])
    private var directory: URL!
    private var asked: [(files: [String], stopsReply: Bool)] = []
    private var answer = LeaveProjectQuestion.Answer.cancel
    private let ask = LeaveProjectQuestion.ask
    private var places: [String?] = []
    private var refused: [String] = []
    private let chooseLocation = LeaveProjectQuestion.chooseLocation
    private let refuseLocation = LeaveProjectQuestion.refuseLocation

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
        LeaveProjectQuestion.chooseLocation = chooseLocation
        LeaveProjectQuestion.refuseLocation = refuseLocation
        for window in windows {
            window.window.close()
            window.window.contentView = nil
            window.services.documents.closeAll()
        }
        windows = []
        Self.gates.withLock { gates in
            gates.values.forEach { $0.letGo() }
            gates = [:]
        }
        UserDefaults.standard.set(false, forKey: SettingsRegistry.agentModeEnabled.key)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Leaving a project

    func testAnotherFolderDoesNotReplaceUnsavedWorkUnasked() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        func openTwo() {
            NotificationCenter.default.post(name: .openRecentProject, object: nil, userInfo: ["path": path("two")])
            wait("the question about notes.txt") { asked.count == (answer == .cancel ? 1 : 2) }
        }

        answer = .cancel
        openTwo()
        XCTAssertEqual(asked.map(\.files), [["notes.txt"]])
        XCTAssertEqual(window.services.conversation.projectRoot, path("one"))
        XCTAssertEqual(unsaved(window), ["edited"])

        answer = .save
        openTwo()
        waitForProject("two", in: window)
        XCTAssertEqual(text("one/notes.txt"), "edited")
        XCTAssertEqual(window.services.conversation.projectRoot, path("two"))
        XCTAssertEqual(asked.count, 2)
    }

    func testAWindowThatStartedInAgentModeAsksToo() throws {
        UserDefaults.standard.set(true, forKey: SettingsRegistry.agentModeEnabled.key)
        let window = try open("one")
        let document = try window.services.documents.open(path("one/notes.txt"))
        document.change(to: "edited", basedOn: document.content)

        XCTAssertFalse(window.files.openFolder(at: path("two")))
        XCTAssertEqual(asked.map(\.files), [["notes.txt"]])
        XCTAssertEqual(window.services.conversation.projectRoot, path("one"))
        XCTAssertEqual(unsaved(window), ["edited"])
    }

    func testSwitchingProjectsInAgentModeAsksToo() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        switchToAgentMode(in: window)

        XCTAssertFalse(window.files.openFolder(at: path("two")))
        XCTAssertEqual(asked.map(\.files), [["notes.txt"]])
        XCTAssertEqual(window.services.conversation.projectRoot, path("one"))
        XCTAssertEqual(unsaved(window), ["edited"])

        answer = .discard
        XCTAssertTrue(window.files.openFolder(at: path("two")))
        waitForProject("two", in: window)
        XCTAssertEqual(window.services.conversation.projectRoot, path("two"))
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
        waitForProject("two", in: window)
        wait("the second worktree's chat history") { conversation.chatHistory.isFor(self.path("two")) }
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(conversation.projectRoot, path("two"))
        XCTAssertTrue(conversation.isProcessing, "the reply stopped unasked")
    }

    func testEveryWayToAnotherProjectAsksAndCancelChangesNothing() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        answer = .cancel
        tryEveryWay(from: window)
        XCTAssertEqual(text("one/notes.txt"), "saved")
    }

    func testAFileThatCannotBeSavedKeepsTheProjectOpenWhicheverWayItIsLeft() throws {
        let window = try open("one")
        let document = try edit(window, "one/notes.txt")
        // A folder in the file's place cannot be written over.
        document.stopWatching()
        try FileManager.default.removeItem(atPath: path("one/notes.txt"))
        try FileManager.default.createDirectory(atPath: path("one/notes.txt/inside"), withIntermediateDirectories: true)
        answer = .save
        tryEveryWay(from: window)
    }

    func testAReplyBeingWrittenIsNotStoppedUnasked() throws {
        let window = try open("one")
        window.services.conversation.runtimeState.isProcessing = true
        answer = .cancel
        NotificationCenter.default.post(name: .openRecentProject, object: nil, userInfo: ["path": path("two")])
        wait("the question about stopping the reply") { !asked.isEmpty }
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

    /// macOS empties the temporary folder, so nobody should save there unawares.
    func testAnUntitledFileIsOfferedItsProjectButNeverTheTemporaryFolder() {
        func start(in project: String?) -> String? {
            let untitled = UntitledFilePlanner.nextUntitledPath(
                selectedFilePath: nil, projectRoot: project, openDocumentPaths: []
            )
            return LeaveProjectQuestion.startFolder(for: untitled)?.path
        }
        XCTAssertNil(start(in: nil))
        XCTAssertEqual(start(in: path("one")), path("one"))
    }

    func testAnUntitledFileNeverTakesThePlaceOfUnsavedEdits() throws {
        let window = try open("one")
        try refuses(draftOf: window, over: window)
    }

    func testAnUntitledFileNeverTakesThePlaceOfUnsavedEditsInAnotherWindow() throws {
        let window = try open("one")
        try refuses(draftOf: window, over: open("one"))
    }

    private func refuses(draftOf window: TestWindow, over other: TestWindow, line: UInt = #line) throws {
        let taken = try edit(other, "one/notes.txt")
        let draft = try newFile(in: window)
        choose([path("one/notes.txt"), path("one/chosen.txt")])
        XCTAssertTrue(LeaveProjectQuestion.saveUntitled(draft), line: line)
        XCTAssertEqual(refused, ["notes.txt"], line: line)
        XCTAssertEqual(text("one/chosen.txt"), "a draft", line: line)
        XCTAssertEqual(text("one/notes.txt"), "saved", line: line)
        XCTAssertTrue(other.services.documents.all[path("one/notes.txt")] === taken, line: line)
        XCTAssertEqual(unsaved(other), ["edited"], line: line)
    }

    func testARefusedPlaceAndThenCancelKeepsTheWindowAndBothTexts() throws {
        let first = try open("one")
        let other = try open("one")
        try edit(other, "one/notes.txt")
        let draft = try newFile(in: first)
        choose([path("one/notes.txt"), nil])
        answer = .save
        XCTAssertFalse(first.services.mayCloseWindow())
        XCTAssertEqual(refused, ["notes.txt"])
        XCTAssertTrue(draft.isUntitledDraft)
        XCTAssertEqual(unsaved(first), ["a draft"])
        XCTAssertEqual(unsaved(other), ["edited"])
        XCTAssertEqual(text("one/notes.txt"), "saved")
    }

    func testAFileSavedOverAnOpenOneIsWhatItsTabShows() throws {
        let window = try open("one")
        try replaces(draftOf: window, over: window)
    }

    func testAFileSavedOverOneOpenInAnotherWindowIsWhatItsTabShows() throws {
        let window = try open("one")
        try replaces(draftOf: window, over: open("one"))
    }

    private func replaces(draftOf window: TestWindow, over other: TestWindow, line: UInt = #line) throws {
        try openFile("one/notes.txt", in: other)
        let draft = try newFile(in: window)
        let untitled = draft.filePath
        // The folder chosen is a link, so the path differs from the tab's.
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: path("one")))
        choose([link.appendingPathComponent("notes.txt").path])
        XCTAssertTrue(LeaveProjectQuestion.saveUntitled(draft), line: line)
        // Read the change a watcher would report, even if the event has yet to arrive.
        draft.readDiskChange()
        XCTAssertEqual(refused, [], line: line)
        XCTAssertEqual(text("one/notes.txt"), "a draft", line: line)
        for shown in [window, other] {
            XCTAssertTrue(shown.services.documents.all[path("one/notes.txt")] === draft, line: line)
            XCTAssertNil(shown.services.documents.all[untitled], line: line)
        }
        XCTAssertEqual(draft.content, "a draft", line: line)
        XCTAssertNil(draft.conflict, line: line)
        XCTAssertFalse(draft.hasUnsavedChanges, line: line)
    }

    func testADraftSavedBeforeTheSecondIsCancelledHasItsNewNameEverywhere() throws {
        let window = try open("one")
        let other = try open("one")
        func drafts() -> [DocumentModel] { window.services.documents.all.values.filter(\.isUntitledDraft) }
        for window in [window, other] {
            ProjectWindows.shared.bringToFront(window.window)
            NotificationCenter.default.post(name: .newFile, object: nil)
        }
        wait("a draft in each window") {
            !drafts().isEmpty && other.services.documents.all.values.contains(where: \.isUntitledDraft)
        }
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
            waitForProject(project, in: window)
        }
        wait("the renamed draft back in its tab") { window.services.documents.all[chosen] != nil }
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
        wait("the first window to close") { !first.services.documents.isInWindow }
        XCTAssertEqual(asked.count, 1, "the other window still has the file")
        XCTAssertEqual(unsaved(last), ["edited"])
        XCTAssertFalse(last.services.mayLeaveProject())
        XCTAssertEqual(asked.count, 2)
    }

    func testAProjectThatFinishesOpeningLateLeavesTheNextOnesTabsAlone() throws {
        var tabs = WorkspaceState.empty
        tabs.openTabPaths = [path("three/notes.txt")]
        WorkspaceStateManager.shared.saveImmediately(state: tabs, for: Workspace(primaryPath: path("three")))
        let window = try open("one")
        let gate = holdOpening(of: "two")
        XCTAssertTrue(window.files.openFolder(at: path("two")))
        wait("the second project to pause") { gate.isWaiting }
        XCTAssertTrue(window.files.openFolder(at: path("three")))
        waitForProject("three", in: window)
        XCTAssertNotNil(window.services.documents.all[path("three/notes.txt")])
        gate.letGo()
        wait("the old scan to return") { gate.hasReturned }

        try openFile("three/more.txt", in: window)
        XCTAssertEqual(Set(window.services.documents.all.keys), [path("three/notes.txt"), path("three/more.txt")])
        XCTAssertTrue(window.files.openFolder(at: path("one")))
        waitForProject("one", in: window)
        wait("the third project's tabs on disk") {
            let state = WorkspaceStateManager.shared.load(for: Workspace(primaryPath: path("three")))
            return state?.openTabPaths.contains(path("three/more.txt")) == true
        }
        let saved = WorkspaceStateManager.shared.load(for: Workspace(primaryPath: path("three")))?.openTabPaths ?? []
        XCTAssertEqual(Set(saved), [path("three/notes.txt"), path("three/more.txt")])
    }

    /// The second project once took over the first one's place in the opening.
    /// The first then stayed "opening" for good, with every file asked of it.
    func testAProjectFinishesOpeningWhileAnotherWindowOpensItsOwn() throws {
        let gate = holdOpening(of: "one")
        let first = try open("one")
        let request = ask(for: "one/more.txt", in: "one")
        XCTAssertFalse(request.follow(in: first.services), "the project was open already")

        let second = try open("two")
        XCTAssertNil(second.services.conversation.openingWorkspace)
        gate.letGo()
        wait("the file in the first project") { request.follow(in: first.services) }
        XCTAssertNil(first.services.conversation.openingWorkspace, "the project never finished opening")
        XCTAssertTrue(request.follow(in: first.services), request.report)
    }

    func testAFileOpensThoughTheChatsCannotBeLoaded() throws {
        // Kept here, so that the window uses this one.
        let services = ProjectServices.at(path("one"))
        services.chatHistory.canonicalSessionLoader = { _ in throw CocoaError(.fileReadCorruptFile) }
        try openFile("one/more.txt", in: try open("one"))
        withExtendedLifetime(services) {}
    }

    func testAFileThatWaitsForItsProjectIsExplained() throws {
        let patience = SystemIntegrationActionHandler.patience
        SystemIntegrationActionHandler.patience = .milliseconds(200)
        defer { SystemIntegrationActionHandler.patience = patience }
        let gate = holdOpening(of: "one")
        let window = try open("one")
        let request = ask(for: "one/more.txt", in: "one")
        func isSaid() -> Bool {
            NotificationManager.shared.notifications.contains {
                $0.message == "The project is still opening" && $0.detail == "more.txt opens when it is ready."
            }
        }
        wait("the notice about the project still opening") { isSaid() }
        XCTAssertTrue(isSaid())
        XCTAssertFalse(request.follow(in: window.services))
        gate.letGo()
        wait("the file that waited for the project") { request.follow(in: window.services) }
        XCTAssertTrue(request.follow(in: window.services), request.report)
    }

}

// MARK: - Closing

extension UnsavedWorkTests {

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
        wait("the hover controller") { owners().contains { $0.0 is HoverEvalController } }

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

    /// A value left behind would keep every type away. The windows are outside
    /// every screen, because the value is shown.
    func testAPausedValueGoesWithItsTabAndItsWindow() throws {
        let debugger = DebugManager.shared
        let before = (debugger.isPaused, debugger.variables)
        defer {
            (debugger.isPaused, debugger.variables) = before
            HoverTooltipWindow.dismiss()
        }
        let other = try open("two")
        let window = try open("one")
        for each in [other, window] { each.window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000)) }
        debugger.isPaused = true
        debugger.variables = ["Locals": [DAPVariable(name: "saved", value: "5", type: nil, variablesReference: 0)]]
        func showValue() throws {
            func editors(_ view: NSView) -> [NativeEditorTextView] {
                (view as? NativeEditorTextView).map { [$0] } ?? view.subviews.flatMap(editors)
            }
            let editor = try XCTUnwrap(editors(try XCTUnwrap(window.window.contentView)).first)
            let hover = try XCTUnwrap(editor.editorCoordinator?.hoverEvalController)
            let letter = try XCTUnwrap(editor.layoutManager).boundingRect(
                forGlyphRange: NSRange(location: 1, length: 1), in: try XCTUnwrap(editor.textContainer))
            let origin = editor.textContainerOrigin
            hover.pointerMoved(to: NSPoint(x: letter.midX + origin.x, y: letter.midY + origin.y))
            wait("the paused value") { HoverTooltipWindow.current?.showsValue == true }
            XCTAssertEqual(HoverTooltipWindow.current?.showsValue, true)
        }
        func assertGone(_ when: String) {
            XCTAssertNil(HoverTooltipWindow.current, when)
            for each in [window, other] {
                HoverTooltipWindow.show(markdown: "```harn\nlet a: int\n```", at: each.window.frame.origin, in: each.window)
                XCTAssertEqual(HoverTooltipWindow.current?.showsValue, false, when)
                XCTAssertTrue(HoverTooltipWindow.current?.parent === each.window, when)
            }
            HoverTooltipWindow.dismiss()
        }

        try openFile("one/notes.txt", in: window)
        wait("the editor for notes.txt") { self.editorTexts(window) == ["saved"] }
        try showValue()
        try openFile("one/more.txt", in: window)
        wait("the old tooltip to close") { HoverTooltipWindow.current == nil }
        assertGone("after another tab was opened")

        try showValue()
        window.window.close()
        assertGone("after the window closed")
    }

    func testTheCloseButtonAsksAboutUnsavedWork() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        let button = try XCTUnwrap(window.window.standardWindowButton(.closeButton))

        answer = .cancel
        button.performClick(nil)
        wait("the close button's question") { asked.count == 1 }
        XCTAssertTrue(window.services.documents.isInWindow)
        // Command-W and the Close menu item.
        window.window.performClose(nil)
        wait("the Close command's question") { asked.count == 2 }
        XCTAssertTrue(window.services.documents.isInWindow)
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(unsaved(window), ["edited"])
        UnsavedChangesManager.shared.updateCrashCopies()
        XCTAssertEqual(CrashCopies.files(in: directory), ["notes.txt"])

        answer = .discard
        button.performClick(nil)
        wait("the window to close") { !window.services.documents.isInWindow }
        XCTAssertEqual(CrashCopies.files(in: directory), [], "a crash would offer what was given up")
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
        wait("the question about the running reply") { !asked.isEmpty }
        XCTAssertEqual(asked.map(\.stopsReply), [true])
        XCTAssertFalse(reply.isCancelled)
        XCTAssertTrue(conversation.isProcessing)

        answer = .discard
        window.window.performClose(nil)
        wait("the reply to stop") { reply.isCancelled && !conversation.isProcessing }
        XCTAssertTrue(reply.isCancelled)
        XCTAssertFalse(conversation.isProcessing)
    }

    /// Something other than the close button closed the window.
    func testEditsNobodyWasAskedAboutStillCountWhenBurinQuits() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        try openFile("one/more.txt", in: window)
        window.window.close()
        wait("the window to close") { !window.services.documents.isInWindow }
        XCTAssertEqual(UnsavedChangesManager.shared.unsavedDocuments.map(\.doc.content), ["edited"])
        XCTAssertNil(OpenDocuments.document(at: path("one/more.txt")), "its saved files are no longer open")
    }
}

// MARK: - What the user does, and what there is then

extension UnsavedWorkTests {
    func testCloseAllAsksOnceBeforeAnyWindowCloses() throws {
        let unchanged = try open("one")
        let changed = try open("two")
        try edit(changed, "two/notes.txt")

        ProjectWindows.shared.closeAll()
        wait("the Close All question") { !asked.isEmpty }
        XCTAssertEqual(asked.map(\.files), [["notes.txt"]])
        for window in [unchanged, changed] {
            XCTAssertTrue(window.services.documents.isInWindow, "a window closed although the person cancelled")
        }
        XCTAssertEqual(unsaved(changed), ["edited"])

        answer = .discard
        ProjectWindows.shared.closeAll()
        wait("both windows to close") { !unchanged.services.documents.isInWindow && !changed.services.documents.isInWindow }
        XCTAssertEqual(asked.count, 2)
        for window in [unchanged, changed] { XCTAssertFalse(window.services.documents.isInWindow) }
        XCTAssertFalse(UnsavedChangesManager.shared.hasUnsavedChanges, "quitting would ask again")
        XCTAssertEqual(text("two/notes.txt"), "saved")
    }

    // MARK: - Save and Save All

    func testAWindowShowsTheFileItsSavePanelNames() throws {
        let window = try open("one")
        let first = try newFile(in: window)
        NotificationCenter.default.post(name: .newFile, object: nil)
        wait("both drafts") { window.services.documents.all.values.filter(\.isUntitledDraft).count == 2 }
        let (untitled, inFront) = (first.filePath, try XCTUnwrap(window.services.selection.path))
        XCTAssertNotEqual(inFront, untitled)
        window.services.documents.all[inFront]?.change(to: "another draft", basedOn: "")
        wait("the second draft in the editor") { self.editorTexts(window) == ["another draft"] }

        var shown: [String?] = []
        var named: [String?] = []
        var read: [[String]] = []
        var mounted: [String] = []
        LeaveProjectQuestion.chooseLocation = { [unowned self] draft in
            shown.append(window.services.selection.path)
            named.append(draft.filePath)
            read.append(editorTexts(window))
            mounted.append("\(editors(window))")
            return draft === first ? URL(fileURLWithPath: path("one/chosen.txt")) : nil
        }
        NotificationCenter.default.post(name: .saveAllFiles, object: nil)
        XCTAssertEqual(named, [untitled, inFront])
        XCTAssertEqual(shown, named)
        XCTAssertEqual(read, [["a draft"], ["another draft"]], "the text in the window; all editors: \(mounted)")
        XCTAssertEqual(window.services.selection.path, inFront, "the file from before did not come back")
        wait("only one editor") { self.editors(window).count == 1 }
        XCTAssertEqual(editors(window).map(\.text), ["another draft"], "an editor stayed behind: \(editors(window))")
    }

    func testAfterASavePanelEachHalfOfASplitEditorShowsItsOwnFile() throws {
        let window = try open("one")
        let draft = try newFile(in: window)
        let split = window.services.selection.splitState
        try openFile("one/notes.txt", in: window)
        wait("notes.txt in the first pane") { split.fileInFocusedPane == self.path("one/notes.txt") }
        let first = split.focusedPane
        split.split(direction: .horizontal)
        try openFile("one/more.txt", in: window)
        wait("both panes to show their files") {
            split.fileInFocusedPane == self.path("one/more.txt") && split.file(for: first) == self.path("one/notes.txt")
        }
        split.focusedPane = first
        let before = split.paneFiles
        XCTAssertEqual(Set(before.values), [path("one/notes.txt"), path("one/more.txt")])

        var during: String?
        LeaveProjectQuestion.chooseLocation = { _ in
            during = split.file(for: first)
            return nil
        }
        NotificationCenter.default.post(name: .saveAllFiles, object: nil)
        XCTAssertEqual(during, draft.filePath)
        XCTAssertEqual(split.paneFiles, before)
        XCTAssertEqual(window.services.selection.path, path("one/notes.txt"))
    }

    /// The file is gone from disk, so its text is only in its tab.
    func testSavingANewFileNeverTakesThePlaceOfAnOpenFileDeletedOnDisk() throws {
        let window = try open("one")
        let deleted = try edit(window, "one/notes.txt")
        try FileManager.default.removeItem(atPath: path("one/notes.txt"))
        let draft = try newFile(in: window)
        choose([path("one/notes.txt"), path("one/chosen.txt")])
        NotificationCenter.default.post(name: .saveFile, object: nil)
        wait("chosen.txt on disk") { self.text("one/chosen.txt") != nil }
        XCTAssertEqual(refused, ["notes.txt"])
        XCTAssertEqual(text("one/chosen.txt"), "a draft")
        XCTAssertTrue(window.services.documents.all[path("one/chosen.txt")] === draft)
        XCTAssertTrue(window.services.documents.all[path("one/notes.txt")] === deleted)
        XCTAssertEqual(unsaved(window), ["edited"])
    }

    func testSaveAllAsksForEachNewFileUntilOneIsCancelled() throws {
        let window = try open("one")
        try edit(window, "one/notes.txt")
        let first = try newFile(in: window)
        NotificationCenter.default.post(name: .newFile, object: nil)
        func drafts() -> [DocumentModel] { window.services.documents.all.values.filter(\.isUntitledDraft) }
        wait("both drafts") { drafts().count == 2 }
        let second = try XCTUnwrap(drafts().first { $0 !== first })
        second.change(to: "another draft", basedOn: second.content)

        // A second panel would find nothing to choose, and stop the test.
        choose([nil])
        NotificationCenter.default.post(name: .saveAllFiles, object: nil)
        wait("the edit saved to notes.txt") { self.text("one/notes.txt") == "edited" }
        XCTAssertEqual(places, [], "no panel opened")
        XCTAssertEqual(text("one/notes.txt"), "edited")
        XCTAssertEqual(unsaved(window).sorted(), ["a draft", "another draft"])
        XCTAssertEqual(drafts().count, 2)

        choose([path("one/chosen.txt"), nil])
        NotificationCenter.default.post(name: .saveAllFiles, object: nil)
        wait("chosen.txt on disk") { self.text("one/chosen.txt") != nil }
        XCTAssertEqual(places, [])
        XCTAssertEqual(text("one/chosen.txt"), "a draft")
        XCTAssertEqual(unsaved(window), ["another draft"])
        XCTAssertTrue(second.isUntitledDraft)
    }

    /// Home and the New Project window open a project with the call at the end.
    private func waysToAnotherProject(from window: TestWindow) -> [(name: String, open: () -> Void)] {
        let two = path("two")
        return [
            ("Recent Projects", {
                NotificationCenter.default.post(name: .openRecentProject, object: nil, userInfo: ["path": two])
            }),
            ("Open Folder", { NotificationCenter.default.post(name: .openFolder, object: nil) }),
            ("New Project", { window.files.openFolder(at: two) })
        ]
    }

    /// Tries them all, in the editor and in agent mode. Each asks once and changes nothing.
    private func tryEveryWay(from window: TestWindow) {
        let chooseFolder = FileSystemModel.chooseFolder
        FileSystemModel.chooseFolder = { [two = path("two")] in URL(fileURLWithPath: two) }
        defer { FileSystemModel.chooseFolder = chooseFolder }
        let conversation = window.services.conversation
        for mode in ["the editor", "agent mode"] {
            if mode == "agent mode" { switchToAgentMode(in: window) }
            for way in waysToAnotherProject(from: window) {
                let name = "\(way.name) in \(mode)"
                asked = []
                way.open()
                wait("the question from \(name)") { !asked.isEmpty }
                XCTAssertEqual(asked.map(\.files), [["notes.txt"]], name)
                XCTAssertEqual(window.files.rootPath, path("one"), name)
                XCTAssertEqual(conversation.projectRoot, path("one"), name)
                XCTAssertEqual(unsaved(window), ["edited"], name)
                XCTAssertNil(conversation.pendingSystemIntegrationAction, "\(name) still waits")
                XCTAssertFalse(conversation.hasDeferredProjectPrompt, "\(name) still holds the chat")
            }
        }
    }

    private func switchToAgentMode(in window: TestWindow) {
        XCTAssertEqual(window.window.titleVisibility, .hidden)
        UserDefaults.standard.set(true, forKey: SettingsRegistry.agentModeEnabled.key)
        NotificationCenter.default.post(name: .toggleAgentMode, object: nil)
        wait("agent mode to show the window title") { window.window.titleVisibility == .visible }
    }

    private func newFile(in window: TestWindow) throws -> DocumentModel {
        ProjectWindows.shared.bringToFront(window.window)
        NotificationCenter.default.post(name: .newFile, object: nil)
        func drafts() -> [DocumentModel] { window.services.documents.all.values.filter(\.isUntitledDraft) }
        wait("a new draft") { !drafts().isEmpty }
        let draft = try XCTUnwrap(drafts().first)
        draft.change(to: "a draft", basedOn: draft.content)
        return draft
    }

    /// What the user chooses in the save panel, one after the other; nil cancels.
    private func choose(_ places: [String?]) {
        self.places = places
        LeaveProjectQuestion.chooseLocation = { [unowned self] _ in
            self.places.removeFirst().map { URL(fileURLWithPath: $0) }
        }
        LeaveProjectQuestion.refuseLocation = { [unowned self] in refused.append($0) }
    }

    /// What the person can see.
    private func editorTexts(_ window: TestWindow) -> [String] { editors(window).filter { $0.alpha > 0 }.map(\.text) }

    /// Until a command ends, SwiftUI keeps the editor it replaced in the window,
    /// fully transparent and behind the new one.
    private func editors(_ window: TestWindow) -> [(text: String, alpha: CGFloat)] {
        func search(_ view: NSView, _ above: CGFloat) -> [(text: String, alpha: CGFloat)] {
            let alpha = view.isHidden ? 0 : view.alphaValue * above
            return (view as? NativeEditorTextView).map { [($0.string, alpha)] } ?? view.subviews.flatMap { search($0, alpha) }
        }
        return window.window.contentView.map { search($0, 1) } ?? []
    }

    private func path(_ name: String) -> String { directory.appendingPathComponent(name).path }
    private func text(_ name: String) -> String? { try? String(contentsOfFile: path(name), encoding: .utf8) }
    private func unsaved(_ window: TestWindow) -> [String] {
        window.services.documents.all.values.filter(\.hasUnsavedChanges).map(\.content)
    }

    /// The project stays "opening" until the gate lets it go on.
    private func holdOpening(of project: String) -> OpeningGate {
        let gate = OpeningGate()
        Self.gates.withLock { $0[path(project)] = gate }
        return gate
    }

    private func open(_ project: String) throws -> TestWindow {
        let window = TestWindow()
        windows.append(window)
        wait("the window to mount") { window.services.window != nil }
        XCTAssertTrue(window.files.openFolder(at: path(project)))
        let gate = Self.gates.withLock { $0[path(project)] }
        waitForProject(project, in: window, heldBy: gate)
        return window
    }

    private func waitForProject(_ project: String, in window: TestWindow, heldBy gate: OpeningGate? = nil) {
        let conversation = window.services.conversation
        let expected = gate == nil ? "to open" : "to reach its held scan"
        wait("project \(project) \(expected)") {
            conversation.projectRoot == path(project) && (gate?.isWaiting ?? (conversation.openingWorkspace == nil))
        }
    }

    @discardableResult
    private func edit(_ window: TestWindow, _ name: String) throws -> DocumentModel {
        let document = try openFile(name, in: window)
        document.change(to: "edited", basedOn: document.content)
        XCTAssertTrue(document.hasUnsavedChanges)
        return document
    }

    /// The last window with the project is asked, so the file opens in no other.
    @discardableResult
    private func openFile(_ name: String, in window: TestWindow) throws -> DocumentModel {
        XCTAssertTrue(window === windows.last)
        let request = ask(for: name, in: String(name.prefix { $0 != "/" }))
        wait("the file \(name)", lastSeen: request.report) { request.follow(in: window.services) }
        return try XCTUnwrap(window.services.documents.all[path(name)])
    }

    /// Asks for a file as Finder does.
    private func ask(for name: String, in project: String) -> FileRequest {
        let request = FileRequest(file: path(name), windows: windows.map(\.services))
        let action = SystemIntegrationAction.openFile(path: path(name), projectPath: path(project))
        SystemIntegrationActionHandler.shared.handle(action)
        return request
    }

    private func wait(
        _ what: String, file: StaticString = #filePath, line: UInt = #line,
        lastSeen: @autoclosure () -> String = "", until isDone: () -> Bool
    ) {
        TestWait.until(what, limit: 300, file: file, line: line, lastSeen: lastSeen()) {
            autoreleasepool {
                for window in windows { window.window.contentView?.layoutSubtreeIfNeeded() }
                return isDone()
            }
        }
    }
}
