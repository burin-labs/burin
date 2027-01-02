import AcceptanceSupport
import BurinCore
import SwiftUI
import XCTest
@testable import BurinApp

/// The title must be set, for the Window menu, Mission Control and VoiceOver,
/// but not drawn: the pane headers are in its place, except in agent mode.
///
/// The windows are never shown. `sceneBridgingOptions` makes SwiftUI treat them
/// as it treats a `WindowGroup`'s, where it writes to the title itself.
@MainActor
final class EditorWindowTitleTests: XCTestCase {
    private final class TitleWindow: NSWindow {
        /// Every value set, so a title shown for one frame is caught too.
        var shown: [Bool] = []
        override var titleVisibility: NSWindow.TitleVisibility {
            didSet { shown.append(titleVisibility == .visible) }
        }
        /// A request from outside brings its window forward. A test's stays off the screen.
        override func makeKeyAndOrderFront(_ sender: Any?) {}
    }

    private var project: URL!
    private var windows: [TitleWindow] = []
    private var opened: [EditorServices] = []

    override func setUp() async throws {
        project = FileManager.default.temporaryDirectory
            .appendingPathComponent("Title-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        for name in ["one.txt", "two.txt"] {
            try name.write(to: project.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }

    override func tearDown() async throws {
        for window in windows {
            window.close()
            window.contentView = nil
        }
        windows = []
        for services in opened { services.documents.closeAll() }
        opened = []
        saveAgentMode(false)
        // The project scan may still be writing here, which makes this fail.
        try? FileManager.default.removeItem(at: project)
    }

    func testTheTitleIsNeverDrawnOverTheHeaders() throws {
        let name = project.lastPathComponent
        let first = openedWindow()
        expectTitle(startingWith: name, in: first, "opening a project")

        for file in ["one.txt", "two.txt", "one.txt"] {
            open(file)
            expectTitle("\(name) \u{2014} \(file)", in: first, "switching to \(file)")
        }

        let document = try XCTUnwrap(opened[0].documents.all.first { $0.key.hasSuffix("one.txt") }?.value)
        document.change(to: document.content + "edited", basedOn: document.content)
        defer { document.discardEdits() }
        XCTAssertTrue(wait { first.isDocumentEdited })
        expectTitle("\(name) \u{2014} one.txt", in: first, "an unsaved edit")

        // AppKit drops every event in the process between "will" and "did", so post both.
        for step in [
            NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
            NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification
        ] { NotificationCenter.default.post(name: step, object: first) }
        open("two.txt")
        expectTitle("\(name) \u{2014} two.txt", in: first, "leaving full screen")

        let second = openedWindow()
        expectTitle(startingWith: name, in: second, "a second window")
        open("one.txt")
        for window in windows { expectTitle("\(name) \u{2014} one.txt", in: window, "a switch with two windows") }
        XCTAssertFalse(windows.contains { $0.shown.contains(true) }, "the title was shown for a moment")

        setAgentMode(true)
        XCTAssertTrue(wait { first.titleVisibility == .visible }, "agent mode has no headers to name the file")
        XCTAssertEqual(first.title, "\(name) \u{2014} one.txt")
        setAgentMode(false)
        XCTAssertTrue(wait { first.titleVisibility == .hidden })
        first.shown = []
        open("two.txt")
        expectTitle("\(name) \u{2014} two.txt", in: first, "after agent mode")
        XCTAssertFalse(first.shown.contains(true))
    }

    func testSplittingAnEditorAndClosingAHalfLeavesTheTitleBarAlone() throws {
        let window = openedWindow()
        open("one.txt")
        let title = "\(project.lastPathComponent) \u{2014} one.txt"
        expectTitle(title, in: window, "opening a file")
        let split = opened[0].selection.splitState
        for step in ["splitting", "closing a half"] {
            if split.isSplit { split.closePane(split.focusedPane) } else { split.split(direction: .horizontal) }
            expectTitle(title, in: window, step)
            XCTAssertTrue(window.titlebarAppearsTransparent, step)
        }
    }

    /// A project takes a while to open, and its last tabs come back at the end.
    func testAFileOpenedMeanwhileStaysInFrontOfTheRestoredTabs() throws {
        let name = project.lastPathComponent
        saveTabs(["one.txt", "two.txt"], of: project)
        try "three.txt".write(to: project.appendingPathComponent("three.txt"), atomically: true, encoding: .utf8)
        let services = EditorServices()
        let window = openWindow(services)
        XCTAssertTrue(wait { window.title == name })
        XCTAssertEqual(openFiles(), [], "the tabs were back before the file was opened")
        open("three.txt")
        waitUntilOpened(project, services)
        XCTAssertEqual(openFiles(), ["one.txt", "three.txt", "two.txt"])
        expectTitle("\(name) \u{2014} three.txt", in: window, "after the tabs are back")
    }

    func testLeavingAgentModeBringsBackTheLastTabs() throws {
        saveTabs(["one.txt", "two.txt"], of: project)
        saveAgentMode(true)
        let services = EditorServices()
        let window = openWindow(services)
        waitUntilOpened(project, services)
        setAgentMode(false)
        expectTitle("\(project.lastPathComponent) \u{2014} two.txt", in: window, "leaving agent mode")
        XCTAssertEqual(openFiles(), ["one.txt", "two.txt"])
    }

    /// Opening a file leaves agent mode, here while the project is still opening.
    func testAFileOpenedFromAgentModeKeepsTheLastTabs() throws {
        saveTabs(["one.txt", "two.txt"], of: project)
        try "three.txt".write(to: project.appendingPathComponent("three.txt"), atomically: true, encoding: .utf8)
        saveAgentMode(true)
        let services = EditorServices()
        let window = openWindow(services)
        XCTAssertTrue(wait { services.conversation.openingWorkspace != nil })
        open("three.txt")
        waitUntilOpened(project, services)
        expectTitle("\(project.lastPathComponent) \u{2014} three.txt", in: window, "after the tabs are back")
        XCTAssertEqual(openFiles(), ["one.txt", "three.txt", "two.txt"])
    }

    func testAnotherProjectInAgentModeGetsItsOwnTabs() throws {
        let other = try makeOtherProject()
        saveTabs(["one.txt", "two.txt"], of: project)
        saveTabs(["four.txt"], of: other)
        saveAgentMode(true)
        let services = EditorServices()
        let window = openWindow(services)
        waitUntilOpened(project, services)
        XCTAssertEqual(services.fileSystem?.openFolder(at: other.path), true)
        waitUntilOpened(other, services)
        setAgentMode(false)
        expectTitle("\(other.lastPathComponent) \u{2014} four.txt", in: window, "the other project")
        XCTAssertEqual(openFiles(), ["four.txt"])
        XCTAssertEqual(savedTabs(of: project), ["one.txt", "two.txt"])
    }

    /// As from Finder, for a project that is not open yet.
    func testAFileOpenedWithItsProjectKeepsTheLastTabs() throws {
        let other = try makeOtherProject()
        saveTabs(["four.txt"], of: other)
        let services = EditorServices()
        let window = openWindow(services, on: nil)
        XCTAssertTrue(wait { services.window != nil })
        let file = other.appendingPathComponent("five.txt").path
        SystemIntegrationActionHandler.shared.handle(.openFile(path: file, projectPath: other.path))
        waitUntilOpened(other, services)
        expectTitle("\(other.lastPathComponent) \u{2014} five.txt", in: window, "the file asked for")
        XCTAssertEqual(openFiles(), ["five.txt", "four.txt"])
    }

    private func makeOtherProject() throws -> URL {
        let other = project.appendingPathComponent("Other-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        for name in ["four.txt", "five.txt"] {
            try name.write(to: other.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        return other
    }

    /// The tabs that were open when a project was last closed, the last one in front.
    private func saveTabs(_ names: [String], of project: URL) {
        var saved = WorkspaceState.empty
        saved.openTabPaths = names.map { project.appendingPathComponent($0).path }
        saved.selectedFilePath = saved.openTabPaths.last
        WorkspaceStateManager.shared.saveImmediately(state: saved, for: Workspace(primaryPath: project.path))
    }

    private func savedTabs(of project: URL) -> [String] {
        let saved = WorkspaceStateManager.shared.load(for: Workspace(primaryPath: project.path))
        return (saved?.openTabPaths ?? []).map { ($0 as NSString).lastPathComponent }
    }

    /// The app says when it is done, which takes as long as its helper processes
    /// need on this machine. The limit only ends a hang.
    private func waitUntilOpened(_ project: URL, _ services: EditorServices) {
        XCTAssertTrue(wait(600) {
            services.conversation.projectRoot == project.path && services.conversation.openingWorkspace == nil
        }, "the project never finished opening")
    }

    private func openFiles() -> [String] {
        opened[0].documents.all.keys.map { ($0 as NSString).lastPathComponent }.sorted()
    }

    /// Waits for the project too, since its last tabs come back at the end.
    private func openedWindow() -> TitleWindow {
        let services = EditorServices()
        let window = openWindow(services)
        waitUntilOpened(project, services)
        return window
    }

    private func openWindow(_ services: EditorServices) -> TitleWindow { openWindow(services, on: project) }

    private func openWindow(_ services: EditorServices, on project: URL?) -> TitleWindow {
        if let project { services.take(.openProject(path: project.path)) }
        let hosting = NSHostingView(rootView: EditorView(
            launchOptions: FirstRunLaunchOptions(arguments: []), services: services
        ))
        hosting.sceneBridgingOptions = .all
        let frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let window = TitleWindow(contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = frame
        window.shown = []
        windows.append(window)
        opened.append(services)
        return window
    }

    /// Opens a file in every window, each in its turn at the front. It asks
    /// once, also of a window still restoring its last tabs: what the user
    /// opens stays.
    private func open(_ name: String) {
        let file = project.appendingPathComponent(name).path
        for window in windows {
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": file])
        }
    }

    private func setAgentMode(_ isOn: Bool) {
        saveAgentMode(isOn)
        NotificationCenter.default.post(name: .toggleAgentMode, object: nil)
    }

    private func saveAgentMode(_ isOn: Bool) {
        UserDefaults.standard.set(isOn, forKey: SettingsRegistry.agentModeEnabled.key)
    }

    private func expectTitle(_ title: String, in window: TitleWindow, _ step: String, line: UInt = #line) {
        expectTitle(startingWith: title, in: window, step, line: line)
        XCTAssertEqual(window.title, title, step, line: line)
    }

    private func expectTitle(startingWith title: String, in window: TitleWindow, _ step: String, line: UInt = #line) {
        XCTAssertTrue(wait { window.title.hasPrefix(title) }, "\(step): the title is \(window.title)", line: line)
        _ = wait(0.3) { false }
        XCTAssertEqual(window.titleVisibility, .hidden, step, line: line)
    }

    private func wait(_ seconds: TimeInterval = 30, until isDone: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !isDone(), Date() < end {
            TestWait.oneTurn()
            for window in windows { window.contentView?.layoutSubtreeIfNeeded() }
        }
        return isDone()
    }
}
