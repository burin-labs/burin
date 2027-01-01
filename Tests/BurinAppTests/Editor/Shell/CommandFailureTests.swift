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
        services.gitService.startMonitoring(projectRoot: folder.path)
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
