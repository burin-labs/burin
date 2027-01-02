import AcceptanceSupport
import BurinCore
import XCTest
@testable import BurinApp

/// Opening another project before the last one has finished opening must not
/// cost either of them the tabs it had.
@MainActor
final class ProjectSwitchTests: XCTestCase {
    /// Holds a search in a project until the test lets it go on.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: Set<String> = []
        private var open: Set<String> = []

        func pass(_ project: String) {
            lock.withLock { _ = waiting.insert(project) }
            while !lock.withLock({ open.contains(project) }) { usleep(5000) }
        }

        func holds(_ project: String) -> Bool { lock.withLock { waiting.contains(project) && !open.contains(project) } }
        func letGo(_ project: String) { lock.withLock { _ = open.insert(project) } }
    }

    private let gate = Gate()
    private var window: MountedEditorWindow!
    private var folder: URL!
    private var otherWindow: MountedEditorWindow?

    /// Two trusted projects with saved tabs, and a window with neither open.
    private func openWindow(fileSystem: FileSystemModel = FileSystemModel()) throws {
        AccessibilityProbe.enable(for: self)
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectSwitch-\(UUID().uuidString)").resolvingSymlinksInPath()
        for project in ["first", "second"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(project), withIntermediateDirectories: true)
            for name in ["a.txt", "b.txt", "c.txt"] {
                try name.write(toFile: path(project, name), atomically: true, encoding: .utf8)
            }
            XCTAssertNotNil(WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: path(project)))
            var state = WorkspaceState.empty
            state.openTabPaths = savedTabs(project)
            state.selectedFilePath = path(project, "b.txt")
            WorkspaceStateManager.shared.saveImmediately(state: state, for: Workspace(primaryPath: path(project)))
        }
        window = try MountedEditorWindow(opensProject: false, services: gatedServices(), fileSystem: fileSystem)
        window.waitForOpenFile()
    }

    private func gatedServices() -> EditorServices {
        let services = EditorServices()
        services.detectRunConfigurations = { [gate] in gate.pass($0); return [] }
        return services
    }

    override func tearDown() async throws {
        guard folder != nil else { return }
        for project in ["first", "second"] {
            gate.letGo(path(project))
            WorkspaceStateManager.shared.clear(for: Workspace(primaryPath: path(project)))
            WorkspaceTrustStore.shared.forget(projectRoot: path(project))
        }
        otherWindow?.close()
        otherWindow = nil
        window?.close()
        window = nil
        try? FileManager.default.removeItem(at: folder)
    }

    func testAProjectLeftWhileItOpensKeepsItsTabs() throws {
        try openWindow()
        open("first")
        choose("first", "c.txt")
        open("second")
        TestWait.until("the first project's new tab on disk") {
            savedTabs(inFileOf: "first").contains(path("first", "c.txt"))
        }
        XCTAssertTrue(Set(savedTabs(inFileOf: "first")).isSuperset(of: savedTabs("first")))

        finishBoth()
    }

    func testAProjectIsOpenWhileTheSearchForItsCommandsGoesOn() throws {
        try openWindow()
        open("first")
        TestWait.until("the first project's tabs") { isOpen("first", "a.txt") && isOpen("first", "b.txt") }
        TestWait.until("the opening page to close") { !saysItIsOpening() }
        XCTAssertTrue(gate.holds(path("first")))
    }

    /// Neither has saved tabs, so Burin looks for a file to show in both.
    func testTheProjectLeftDoesNotEndTheOpeningOfTheNext() throws {
        let search = Gate()
        try openWindow(fileSystem: FileSystemModel(preferredLandingScanner: { root in
            search.pass(root)
            return nil
        }))
        defer { ["first", "second"].forEach { search.letGo(path($0)) } }
        // A held search keeps a thread of the pool they all share.
        ["first", "second"].forEach { gate.letGo(path($0)) }
        for project in ["first", "second"] {
            WorkspaceStateManager.shared.clear(for: Workspace(primaryPath: path(project)))
            window.fileSystem.openFolder(at: path(project))
            TestWait.until("the search for a first file in \(project)") { search.holds(path(project)) }
        }
        search.letGo(path("first"))
        window.settle(0.5)
        XCTAssertTrue(saysItIsOpening(), "the first project ended the opening of the second")
        search.letGo(path("second"))
        TestWait.until("the second project to open") { !saysItIsOpening() }
    }

    func testGoingStraightBackKeepsATabOpenedJustBefore() throws {
        try openWindow()
        gate.letGo(path("first"))
        window.fileSystem.openFolder(at: path("first"))
        TestWait.until("the first project's tabs") { isOpen("first", "b.txt") }
        choose("first", "c.txt")
        open("second")
        window.fileSystem.openFolder(at: path("first"))
        TestWait.until("the first project's tabs again") { isOpen("first", "b.txt") }
        XCTAssertTrue(isOpen("first", "c.txt"))
    }

    /// The project left has no saved tabs, so Burin looks for a file to show first.
    func testAFileFoundForTheProjectLeftStaysOutOfTheNext() throws {
        let search = Gate()
        try openWindow(fileSystem: FileSystemModel(preferredLandingScanner: { root in
            search.pass(root)
            return root + "/a.txt"
        }))
        WorkspaceStateManager.shared.clear(for: Workspace(primaryPath: path("first")))
        gate.letGo(path("first"))
        window.fileSystem.openFolder(at: path("first"))
        TestWait.until("the search for a first file") { search.holds(path("first")) }

        open("second")
        search.letGo(path("first"))
        window.settle(0.5)
        TestWait.until("the second project's tabs") { isOpen("second", "b.txt") }
        WorkspaceStateManager.shared.finishSaving()
        XCTAssertEqual(window.services.selection.path, path("second", "b.txt"))
        XCTAssertEqual(savedTabs(inFileOf: "second"), savedTabs("second"))
    }

    func testRunNeverStartsACommandOfTheProjectLeft() throws {
        try openWindow()
        gate.letGo(path("first"))
        window.fileSystem.openFolder(at: path("first"))
        TestWait.until("the first project's tabs") { isOpen("first", "b.txt") }
        addCommand(to: "first", in: window)
        run(in: window)
        XCTAssertEqual(started(in: window), [command("first")])

        XCTAssertTrue(window.fileSystem.openFolder(at: path("second")))
        run(in: window)
        XCTAssertEqual(started(in: window), [command("first")], "right after the project changed")
        TestWait.until("the second project opening") { gate.holds(path("second")) }
        run(in: window)
        XCTAssertEqual(started(in: window), [command("first")], "while the second project opens")
    }

    func testRunWorksRightAfterASwitchAndOnceTheOpenProjectIsTrusted() throws {
        try openWindow()
        WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: path("second"))
        gate.letGo(path("first"))
        window.fileSystem.openFolder(at: path("first"))
        TestWait.until("the first project's tabs") { isOpen("first", "b.txt") }
        open("second")
        addCommand(to: "second", in: window)
        run(in: window)
        XCTAssertEqual(started(in: window), [], "before the folder is trusted")

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: path("second"))
        run(in: window)
        XCTAssertEqual(started(in: window), [command("second")], "right after trust is given")

        addCommand(to: "first", in: window)
        window.fileSystem.openFolder(at: path("first"))
        run(in: window)
        XCTAssertEqual(started(in: window), [command("second"), command("first")], "right after the switch")
    }

    func testRunNeverStartsACommandOfAnotherWindowsProject() throws {
        try openWindow()
        let other = try openBoth(otherOn: "second")
        addCommand(to: "first", in: window)
        addCommand(to: "second", in: other)

        run(in: window)
        XCTAssertEqual(started(in: window), [command("first")])
        XCTAssertEqual(started(in: other), [])
        run(in: other)
        XCTAssertEqual(started(in: window), [command("first")])
        XCTAssertEqual(started(in: other), [command("second")])
    }

    /// As the menu and the keyboard send it, without naming a window.
    func testRunStartsOnlyInTheWindowInFront() throws {
        let other = try openBoth(otherOn: "second")
        addCommand(to: "first", in: window)
        addCommand(to: "second", in: other)

        window.bringToFront()
        NotificationCenter.default.post(name: .runSelectedConfiguration, object: nil)
        XCTAssertEqual(started(in: window), [command("first")])
        XCTAssertEqual(started(in: other), [])
    }

    func testTwoWindowsOpeningOneProjectTogetherKeepEachOthersEntries() throws {
        try openWindow()
        let other = try MountedEditorWindow(opensProject: false, services: gatedServices())
        otherWindow = other
        other.waitForOpenFile()
        for window in [window!, other] { window.fileSystem.openFolder(at: path("first")) }
        TestWait.until("the project opening") { gate.holds(path("first")) }
        addCommand(to: "first", in: window)
        addCommand(to: "first", in: other)
        gate.letGo(path("first"))
        TestWait.until("both windows' tabs") {
            isOpen("first", "b.txt") && other.services.documents[path("first", "b.txt")] != nil
        }

        XCTAssertTrue(window.services.runConfigurations(in: path("first")) === other.services.runConfigurations(in: path("first")))
        XCTAssertEqual(RunConfigurationManager(projectRoot: path("first")).configurations.count, 2, "one saved over the other")
    }

    /// Two lists would each save over the other's entries.
    func testAWindowThatChangesItsProjectLeavesTheSharedListToTheOther() throws {
        let other = try openBoth(otherOn: "first")
        let list = window.services.runConfigurations(in: path("first"))
        XCTAssertTrue(list === other.services.runConfigurations(in: path("first")))

        window.fileSystem.openFolder(at: path("second"))
        TestWait.until("the second project's tabs") { isOpen("second", "b.txt") }
        XCTAssertTrue(list === other.services.runConfigurations(in: path("first")), "the other window lost it")
        XCTAssertFalse(list === window.services.runConfigurations(in: path("second")))
    }

    private func openBoth(otherOn project: String) throws -> MountedEditorWindow {
        try openWindow()
        gate.letGo(path("first"))
        gate.letGo(path("second"))
        window.fileSystem.openFolder(at: path("first"))
        TestWait.until("the first project's tabs") { isOpen("first", "b.txt") }
        let other = try MountedEditorWindow(opensProject: false, services: gatedServices())
        otherWindow = other
        other.waitForOpenFile()
        other.fileSystem.openFolder(at: path(project))
        TestWait.until("the other window's tabs") { other.services.documents[path(project, "b.txt")] != nil }
        return other
    }

    /// Harmless, and it leaves a trace in the test's own folder.
    private func command(_ project: String) -> String { "touch '\(folder.path)/\(project)-ran'" }

    private func addCommand(to project: String, in window: MountedEditorWindow) {
        let configuration = RunConfiguration(name: project, command: command(project))
        let key = "burin_runChoices", saved = UserDefaults.standard.dictionary(forKey: key)
        addTeardownBlock { UserDefaults.standard.set(saved, forKey: key) }
        let list = window.services.runConfigurations(in: path(project))
        list.addConfiguration(configuration)
        list.selectConfiguration(id: configuration.id)
    }

    private func run(in window: MountedEditorWindow) {
        NotificationCenter.default.post(name: .runSelectedConfiguration, object: window.services)
    }

    private func started(in window: MountedEditorWindow) -> [String] {
        window.services.terminalTabManager.sessions.compactMap(\.initialCommand)
    }

    /// Its review would be out of sight of the project it is about.
    func testAPullRequestClosesWithItsProject() throws {
        try openWindow()
        try closesItsPullRequest(whenLeaving: "first")
    }

    func testAPullRequestClosesWithAProjectOpenedThroughALink() throws {
        try openWindow()
        try FileManager.default.createSymbolicLink(atPath: path("linked"), withDestinationPath: path("first"))
        defer { gate.letGo(path("linked")) }
        try closesItsPullRequest(whenLeaving: "linked")
    }

    private func closesItsPullRequest(whenLeaving project: String) throws {
        open(project)
        let service = window.services.gitHubService
        let root = try XCTUnwrap(window.fileSystem.rootPath)
        var isDetected = false
        // As its panel does when it shows.
        Task { await service.detectRepo(projectRoot: root); isDetected = true }
        TestWait.until("the repository looked up") { isDetected }
        let json = """
        {"id": 1, "number": 7, "title": "A change", "state": "open", "user": {"id": 1, "login": "someone", "avatar_url": ""},
         "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z",
         "head": {"ref": "change", "sha": "abc"}, "base": {"ref": "main", "sha": "def", "repo": {"full_name": "example/first"}}}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        service.open(try decoder.decode(GitHubPR.self, from: Data(json.utf8)))
        window.settle(0.3)
        XCTAssertNotNil(service.review)

        open("second")
        TestWait.until("the pull request closed") { service.review == nil }
    }

    private func path(_ project: String, _ name: String = "") -> String {
        folder.appendingPathComponent(project).appendingPathComponent(name).standardizedFileURL.path
    }

    private func savedTabs(_ project: String) -> [String] { ["a.txt", "b.txt"].map { path(project, $0) } }

    private func savedTabs(inFileOf project: String) -> [String] {
        WorkspaceStateManager.shared.load(for: Workspace(primaryPath: path(project)))?.openTabPaths ?? []
    }

    private func isOpen(_ project: String, _ name: String) -> Bool { window.services.documents[path(project, name)] != nil }

    private func open(_ project: String) {
        XCTAssertTrue(window.fileSystem.openFolder(at: path(project)))
        TestWait.until("the \(project) project opening") { gate.holds(path(project)) }
    }

    private func choose(_ project: String, _ name: String) {
        window.services.selection.path = path(project, name)
        TestWait.until("the chosen file") { isOpen(project, name) }
    }

    private func saysItIsOpening() -> Bool {
        let hosting = window.hosting
        guard let frame = hosting.window?.convertToScreen(hosting.convert(hosting.bounds, to: nil)) else { return false }
        return AccessibilityProbe.texts(in: hosting, inside: frame).contains(L10n.ProjectLanding.opening)
    }

    private func finishBoth() {
        gate.letGo(path("first"))
        gate.letGo(path("second"))
        TestWait.until("the second project's tabs") { isOpen("second", "a.txt") && isOpen("second", "b.txt") }
        WorkspaceStateManager.shared.finishSaving()
        for project in ["first", "second"] {
            XCTAssertTrue(Set(savedTabs(inFileOf: project)).isSuperset(of: savedTabs(project)), "\(project) lost tabs")
        }
    }
}
