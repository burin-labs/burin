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
    }

    private var project: URL!
    private var windows: [TitleWindow] = []
    private var agentMode: Any?

    override func setUp() async throws {
        agentMode = UserDefaults.standard.object(forKey: SettingsRegistry.agentModeEnabled.key)
        UserDefaults.standard.set(false, forKey: SettingsRegistry.agentModeEnabled.key)
        project = FileManager.default.temporaryDirectory
            .appendingPathComponent("Title-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        for name in ["one.txt", "two.txt"] {
            try name.write(to: project.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        setenv("BURIN_UI_AUTOMATION", "1", 1)
        setenv("BURIN_UI_TEST_PROJECT_PATH", project.path, 1)
    }

    override func tearDown() async throws {
        for window in windows { window.contentView = nil }
        windows = []
        unsetenv("BURIN_UI_AUTOMATION")
        unsetenv("BURIN_UI_TEST_PROJECT_PATH")
        UserDefaults.standard.set(agentMode, forKey: SettingsRegistry.agentModeEnabled.key)
        try FileManager.default.removeItem(at: project)
    }

    func testTheTitleIsNeverDrawnOverTheHeaders() throws {
        let name = project.lastPathComponent
        let first = openWindow()
        expectTitle(name, in: first, "opening a project")

        for file in ["one.txt", "two.txt", "one.txt"] {
            open(file)
            expectTitle("\(name) \u{2014} \(file)", in: first, "switching to \(file)")
        }

        let document = try XCTUnwrap(UnsavedChangesManager.shared.openDocuments.first { $0.key.hasSuffix("one.txt") }?.value)
        document.content += "edited"
        XCTAssertTrue(wait { first.isDocumentEdited })
        expectTitle("\(name) \u{2014} one.txt", in: first, "an unsaved edit")

        // AppKit drops every event in the process between "will" and "did", so post both.
        for step in [
            NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
            NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification
        ] { NotificationCenter.default.post(name: step, object: first) }
        open("two.txt")
        expectTitle("\(name) \u{2014} two.txt", in: first, "leaving full screen")

        let second = openWindow()
        expectTitle(name, in: second, "a second window")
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

    private func openWindow() -> TitleWindow {
        let hosting = NSHostingView(rootView: EditorView(
            initialProjectPath: project.path, launchOptions: FirstRunLaunchOptions(arguments: []), services: EditorServices()
        ))
        hosting.sceneBridgingOptions = .all
        let frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let window = TitleWindow(contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = frame
        window.shown = []
        windows.append(window)
        return window
    }

    private func open(_ name: String) {
        NotificationCenter.default.post(
            name: .openFileInEditor, object: nil, userInfo: ["filePath": project.appendingPathComponent(name).path]
        )
    }

    private func setAgentMode(_ isOn: Bool) {
        UserDefaults.standard.set(isOn, forKey: SettingsRegistry.agentModeEnabled.key)
        NotificationCenter.default.post(name: .toggleAgentMode, object: nil)
    }

    private func expectTitle(_ title: String, in window: TitleWindow, _ step: String, line: UInt = #line) {
        XCTAssertTrue(wait { window.title == title }, "\(step): the title is \(window.title)", line: line)
        _ = wait(0.3) { false }
        XCTAssertEqual(window.titleVisibility, .hidden, step, line: line)
    }

    private func wait(_ seconds: TimeInterval = 30, until isDone: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !isDone(), Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            for window in windows { window.contentView?.layoutSubtreeIfNeeded() }
        }
        return isDone()
    }
}
