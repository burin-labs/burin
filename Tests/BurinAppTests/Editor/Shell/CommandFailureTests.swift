import SwiftUI
import XCTest
@testable import BurinApp

/// A command the person gave must say where they are looking that it failed.
/// Before, it only raised the number at the bell. The windows are never shown.
@MainActor
final class CommandFailureTests: XCTestCase {
    /// Keeps a sheet instead of showing it.
    private final class SheetWindow: NSWindow {
        var sheet: NSWindow?
        override func beginSheet(_ sheetWindow: NSWindow, completionHandler: ((NSApplication.ModalResponse) -> Void)?) {
            sheet = sheetWindow
        }
    }

    private var folder: URL!
    private var window: SheetWindow!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Failure-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        AccessibilityProbe.enable()
    }

    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
        try? FileManager.default.removeItem(at: folder)
    }

    func testAFailedPushShowsItsReasonOnTheWindow() {
        let services = EditorServices()
        open(EditorView(
            initialProjectPath: nil, launchOptions: FirstRunLaunchOptions(arguments: []), services: services
        ))
        // Not a repository, so Git refuses.
        services.gitService.startMonitoring(projectRoot: folder.path)
        let notices = NotificationManager.shared.notifications.count

        for (command, title) in [(Notification.Name.gitPush, "Push failed"), (.gitPull, "Pull failed")] {
            window.sheet = nil
            NotificationCenter.default.post(name: command, object: nil)
            XCTAssertTrue(wait { self.window.sheet != nil }, "\(title): nothing appeared on the window")
            let shown = window.sheet?.contentView.map(labels) ?? []
            XCTAssertTrue(shown.contains(title), "\(shown)")
            XCTAssertTrue(shown.contains { $0.contains("not a git repository") }, "\(shown)")
        }
        XCTAssertEqual(NotificationManager.shared.notifications.count, notices, "said twice")
    }

    func testTheCommitWindowSaysWhyACommitOrPushFailed() async throws {
        let git = GitService()
        git.startMonitoring(projectRoot: folder.path)
        for arguments in [
            ["init", "-b", "main"], ["config", "user.name", "Test"], ["config", "user.email", "test@example.com"],
            ["config", "commit.gpgsign", "false"]
        ] {
            let result = await git.runGitWithStatus(arguments, at: folder.path)
            XCTAssertEqual(result.exitCode, 0, result.stderr)
        }
        try "one".write(to: folder.appendingPathComponent("one.txt"), atomically: true, encoding: .utf8)
        try await git.stageAll()
        // As if another Git command was still running.
        let lock = folder.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)

        open(GitCommitView(gitService: git, commitMessage: "First"))
        press("Commit")
        XCTAssertTrue(wait { self.shows("Commit failed") && self.shows("index.lock") }, "\(texts())")

        try FileManager.default.removeItem(at: lock)
        press("Commit & Push")
        XCTAssertTrue(wait { self.shows("Committed, but the push failed") }, "\(texts())")
        XCTAssertFalse(shows("Commit failed"))
    }

    func testAnAnswerClosesByItself() {
        let text = NSTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        text.string = "value"
        open(Color.clear)
        window.contentView = text
        HoverTooltipWindow.showAnswer("No definition found", of: text)
        XCTAssertNotNil(HoverTooltipWindow.current)
        XCTAssertTrue(wait { HoverTooltipWindow.current == nil })
    }

    func testAnAnswerFindsTheEditorWithoutTheKeyboard() {
        let editor = NativeEditorTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        let field = NSTextField(frame: CGRect(x: 0, y: 200, width: 300, height: 20))
        open(Color.clear)
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 220))
        content.addSubview(field)
        window.contentView = content
        XCTAssertNil(HoverTooltipWindow.editor(in: window))
        content.addSubview(editor)
        window.makeFirstResponder(field)
        XCTAssertTrue(HoverTooltipWindow.editor(in: window) === editor)
    }

    /// Before, it only raised the number at the bell.
    func testRunWithoutAConfigurationOpensTheWindowThatMakesOne() {
        let environment = ["BURIN_UI_AUTOMATION": "1", "BURIN_UI_TEST_PROJECT_PATH": folder.path]
        let saved = ProcessInfo.processInfo.environment
        for (key, value) in environment { setenv(key, value, 1) }
        defer {
            for key in environment.keys {
                if let value = saved[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        let fileSystem = FileSystemModel()
        open(EditorView(
            initialProjectPath: folder.path, launchOptions: FirstRunLaunchOptions(arguments: []),
            services: EditorServices(), fileSystem: fileSystem
        ))
        XCTAssertTrue(wait { fileSystem.rootPath != nil }, "the project never opened")
        RunConfigurationManager.shared.configurations = []
        window.sheet = nil

        NotificationCenter.default.post(name: .runSelectedConfiguration, object: nil)

        XCTAssertTrue(wait {
            self.window.sheet?.contentView.map {
                !AccessibilityProbe.elements(L10n.RunConfigurations.add, in: $0).isEmpty
            } ?? false
        }, "the window with the run configurations did not open")
    }

    private func open(_ view: some View) {
        let frame = CGRect(x: -9000, y: -9000, width: 1280, height: 800)
        window = SheetWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        _ = wait(1) { false }
    }

    private func press(_ label: String, line: UInt = #line) {
        var button: NSAccessibilityProtocol?
        XCTAssertTrue(wait {
            button = AccessibilityProbe.elements(label, in: self.window.contentView!)
                .first { $0.accessibilityRole() == .button && $0.isAccessibilityEnabled() }
            return button != nil
        }, "no button \(label): \(texts())", line: line)
        _ = button?.accessibilityPerformPress()
    }

    private func texts() -> [String] {
        AccessibilityProbe.texts(in: window.contentView!, inside: .infinite)
    }

    private func shows(_ text: String) -> Bool { texts().contains { $0.contains(text) } }

    private func labels(in view: NSView) -> [String] {
        ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
    }

    private func wait(_ seconds: TimeInterval = 20, until isDone: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !isDone(), Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        return isDone()
    }
}
