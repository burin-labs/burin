import AcceptanceSupport
import BurinCore
import SwiftUI
import XCTest
@testable import BurinApp

/// A command the person gave must say where they are looking that it failed.
/// Before, it only raised the number at the bell. The windows are never shown.
@MainActor
final class CommandFailureTests: XCTestCase {
    /// Keeps a sheet instead of showing it.
    private final class SheetWindow: NSWindow {
        var shownSheet: NSWindow?
        /// SwiftUI opens a sheet only in a window that says it is visible.
        var saysItIsVisible = false
        override var isVisible: Bool { saysItIsVisible || super.isVisible }
        override func beginSheet(_ sheetWindow: NSWindow, completionHandler: ((NSApplication.ModalResponse) -> Void)?) {
            shownSheet = sheetWindow
        }
    }

    private var folder: URL!
    private var window: SheetWindow!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Failure-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Git runs only in a trusted folder.
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: folder.path)
        AccessibilityProbe.enable(for: self)
    }

    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
        WorkspaceTrustStore.shared.forget(projectRoot: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }

    func testAFailedPushShowsItsReasonOnTheWindow() {
        let services = EditorServices()
        open(EditorView(
            initialProjectPath: nil, launchOptions: FirstRunLaunchOptions(arguments: []), services: services
        ))
        TestWait.steady("the window's texts", turns: 30) { texts() }
        // Not a repository, so Git refuses.
        services.gitService.refresh(projectRoot: folder.path)
        let notices = NotificationManager.shared.notifications.count

        for (command, title) in [(Notification.Name.gitPush, "Push failed"), (.gitPull, "Pull failed")] {
            window.shownSheet = nil
            NotificationCenter.default.post(name: command, object: nil)
            TestWait.until("\(title) on the window") { window.shownSheet != nil }
            let shown = window.shownSheet?.contentView.map(labels) ?? []
            XCTAssertTrue(shown.contains(title), "\(shown)")
            XCTAssertTrue(shown.contains { $0.contains("not a git repository") }, "\(shown)")
        }
        WorkspaceTrustStore.shared.forget(projectRoot: folder.path)
        window.shownSheet = nil
        NotificationCenter.default.post(name: .gitPush, object: nil)
        TestWait.until("that the folder is not trusted") { window.shownSheet != nil }
        let shown = window.shownSheet?.contentView.map(labels) ?? []
        XCTAssertTrue(shown.contains(GitService.needsTrustMessage), "\(shown)")
        XCTAssertEqual(NotificationManager.shared.notifications.count, notices, "said twice")
    }

    func testTheCommitWindowSaysWhyACommitOrPushFailed() async throws {
        let git = GitService()
        git.refresh(projectRoot: folder.path)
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

        WorkspaceTrustStore.shared.forget(projectRoot: folder.path)
        open(GitCommitView(gitService: git, commitMessage: "First"))
        await press("Commit")
        await TestWait.until("that the folder is not trusted", lastSeen: "\(texts())") {
            shows("Commit failed\n\(GitService.needsTrustMessage)")
        }

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: folder.path)
        await press("Commit")
        await TestWait.until("why the commit failed", lastSeen: "\(texts())") { shows("Commit failed") && shows("index.lock") }

        try FileManager.default.removeItem(at: lock)
        await press("Commit & Push")
        await TestWait.until("that only the push failed", lastSeen: "\(texts())") { shows("Committed, but the push failed") }
        XCTAssertFalse(shows("Commit failed"))
    }

    func testAnAnswerClosesByItself() {
        let text = NSTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        text.string = "value"
        open(Color.clear)
        window.contentView = text
        HoverTooltipWindow.showAnswer("No definition found", of: text)
        XCTAssertNotNil(HoverTooltipWindow.current)
        TestWait.until("the answer closed") { HoverTooltipWindow.current == nil }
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

    /// Before, it only raised the number at the bell. Another window, whose
    /// project has a command, stays as it is.
    func testRunWithoutAConfigurationOpensTheWindowThatMakesOne() {
        let environment = ["BURIN_UI_AUTOMATION": "1", "BURIN_UI_TEST_PROJECT_PATH": folder.path]
        let saved = ProcessInfo.processInfo.environment
        let manager = RunConfigurationManager.shared
        let (configurations, selected) = (manager.configurations, manager.selectedConfigId)
        for (key, value) in environment { setenv(key, value, 1) }
        defer {
            manager.configurations = configurations
            manager.selectedConfigId = selected
            for key in environment.keys {
                if let value = saved[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        let services = EditorServices()
        openProject(folder, services: services)
        let asked = window!

        let otherFolder = folder.appendingPathComponent("other")
        XCTAssertNoThrow(try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true))
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: otherFolder.path)
        setenv("BURIN_UI_TEST_PROJECT_PATH", otherFolder.path, 1)
        openProject(otherFolder, services: EditorServices())
        let other = window!
        window = asked
        defer {
            other.contentView = nil
            WorkspaceTrustStore.shared.forget(projectRoot: otherFolder.path)
        }
        manager.configurations = [RunConfiguration(name: "other", command: "true")]
        manager.selectedConfigId = manager.configurations[0].id
        XCTAssertNotNil(manager.configurationToRun(in: otherFolder.path, activeFilePath: nil), "the list is not the other project's")
        for window in [asked, other] {
            window.shownSheet = nil
            window.saysItIsVisible = true
        }

        NotificationCenter.default.post(name: .runSelectedConfiguration, object: services)

        TestWait.until("the window with the run configurations") {
            guard let content = window.shownSheet?.contentView else { return false }
            content.layoutSubtreeIfNeeded()
            return !AccessibilityProbe.elements(L10n.RunConfigurations.add, in: content).isEmpty
        }
        XCTAssertNil(other.shownSheet, "the other window asked for a configuration too")
    }

    private func openProject(_ folder: URL, services: EditorServices) {
        let fileSystem = FileSystemModel()
        open(EditorView(
            initialProjectPath: folder.path, launchOptions: FirstRunLaunchOptions(arguments: [], welcomesNewUsers: false),
            services: services, fileSystem: fileSystem
        ))
        TestWait.until("the project open") { fileSystem.rootPath == folder.path }
        TestWait.steady("the window's texts", turns: 30) { texts() }
    }

    private func open(_ view: some View) {
        let frame = CGRect(x: -9000, y: -9000, width: 1280, height: 800)
        window = SheetWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
    }

    private func press(_ label: String, line: UInt = #line) async {
        var button: NSAccessibilityProtocol?
        await TestWait.until("the button \(label)", line: line, lastSeen: "\(texts())") {
            window.contentView!.layoutSubtreeIfNeeded()
            button = AccessibilityProbe.elements(label, in: window.contentView!)
                .first { $0.accessibilityRole() == .button && $0.isAccessibilityEnabled() }
            return button != nil
        }
        _ = button?.accessibilityPerformPress()
    }

    private func texts() -> [String] {
        window.contentView!.layoutSubtreeIfNeeded()
        return AccessibilityProbe.texts(in: window.contentView!, inside: .infinite)
    }

    private func shows(_ text: String) -> Bool { texts().contains { $0.contains(text) } }

    private func labels(in view: NSView) -> [String] {
        ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
    }
}
