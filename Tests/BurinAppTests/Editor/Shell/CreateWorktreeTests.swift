import AcceptanceSupport
import BurinCore
import XCTest
@testable import BurinApp

/// "Create & Open" in the worktree sheet, in an app started from the Dock: such
/// an app runs in "/", where nothing can be written.
@MainActor
final class CreateWorktreeTests: XCTestCase {
    private var window: MountedEditorWindow!
    private var savedFolder = ""
    private var savedHarn: String?
    private let openNew = ProjectWindows.shared.openNew
    private var newWindows = 0
    private var worktree: URL { URL(fileURLWithPath: window.directory.path + "-feature") }

    override func setUp() async throws {
        savedFolder = FileManager.default.currentDirectoryPath
        savedHarn = ProcessInfo.processInfo.environment["BURIN_HARN_BINARY"]
        _ = SystemIntegrationActionHandler.shared.takeWaiting()
        ProjectWindows.shared.isStarting = false
        ProjectWindows.shared.openNew = { [unowned self] in newWindows += 1 }
    }

    override func tearDown() async throws {
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(savedFolder))
        if let savedHarn { setenv("BURIN_HARN_BINARY", savedHarn, 1) } else { unsetenv("BURIN_HARN_BINARY") }
        ProjectWindows.shared.openNew = openNew
        _ = SystemIntegrationActionHandler.shared.takeWaiting()
        if let window {
            for folder in [worktree, window.directory] { WorkspaceTrustStore.shared.forget(projectRoot: folder.path) }
            try? FileManager.default.removeItem(at: worktree)
            window.close()
        }
        window = nil
    }

    func testAProjectWithSavedSettingsGetsItsWorktree() throws {
        try openForm(savedSettings: true)
        try create()
        TestWait.until("the worktree", lastSeen: texts().joined(separator: " | ")) { worktreeExists }
        TestWait.until("a window for it") { newWindows == 1 }
        XCTAssertEqual(SystemIntegrationActionHandler.shared.takeWaiting(), [.openProject(path: worktree.path)])
    }

    func testAProjectWithoutSettingsNeedsNoCheck() throws {
        try openForm(savedSettings: false)
        try breakHarn()
        try create()
        TestWait.until("the worktree", lastSeen: texts().joined(separator: " | ")) { worktreeExists }
        XCTAssertFalse(FileManager.default.fileExists(atPath: RepoEnvironmentProfile.path(projectRoot: window.directory.path)))
    }

    /// The assistant reads the setup commands from the saved settings.
    func testATypedSetupCommandIsSaved() throws {
        try openForm(savedSettings: false)
        let content = try XCTUnwrap(window.sheet?.contentView)
        let before = textViews(in: content)
        _ = elements(L10n.Worktrees.addSetupCommand).first?.accessibilityPerformPress()
        TestWait.until("the new command's text field") { textViews(in: content).count > before.count }
        let field = try XCTUnwrap(textViews(in: content).first { !before.contains($0) })
        XCTAssertTrue(window.sheet?.makeFirstResponder(field) == true)
        field.insertText("true", replacementRange: NSRange(location: 0, length: 0))
        window.settle(0.3)
        try create()
        TestWait.until("the worktree", lastSeen: texts().joined(separator: " | ")) { worktreeExists }
        XCTAssertEqual(try RepoEnvironmentProfile.load(projectRoot: window.directory.path)?.setupCommands.map(\.command), ["true"])
    }

    func testTheReasonStandsBesideTheButton() throws {
        try openForm(savedSettings: true)
        try breakHarn()
        try create()
        TestWait.until("the reason", lastSeen: texts().joined(separator: " | ")) { texts().contains { $0.contains("disk is full") } }
        XCTAssertFalse(worktreeExists)

        // Both are in view before anyone scrolls: the dismiss button stands beside the reason.
        let sheet = try XCTUnwrap(window.sheet)
        let button = try XCTUnwrap(elements(L10n.Worktrees.createAndOpen).first).accessibilityFrame()
        let form = try XCTUnwrap(scrollers(in: try XCTUnwrap(sheet.contentView)).map {
            sheet.convertToScreen($0.convert($0.bounds, to: nil))
        }.first { $0.contains(button) }, "the button at \(button) is cut off")
        XCTAssertTrue(elements(L10n.Common.dismiss).contains { form.contains($0.accessibilityFrame()) }, "the reason is cut off")
        XCTAssertLessThan(sheet.frame.height, 600, "too high for the smallest MacBook screen")
    }

    private var worktreeExists: Bool { FileManager.default.fileExists(atPath: worktree.appendingPathComponent(".git").path) }

    /// Opens the sheet as the menu does, and the form with its plus button.
    private func openForm(savedSettings: Bool) throws {
        AccessibilityProbe.enable()
        window = try MountedEditorWindow(files: ["README.md": "A project\n"]) { directory in
            try self.git("init", "-q", "-b", "main", in: directory)
            try self.git("add", "README.md", in: directory)
            try self.git(
                "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                "commit", "-q", "-m", "First", in: directory
            )
            // The app asks for this when a project opens; a test has nobody to ask.
            WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: directory.path)
        }
        let conversation = window.services.conversation
        TestWait.until("the project") { conversation.projectRoot == window.directory.path && conversation.openingWorkspace == nil }
        let settings = RepoEnvironmentProfile.path(projectRoot: window.directory.path)
        if savedSettings {
            try RepoEnvironmentProfile().save(projectRoot: window.directory.path)
        } else {
            try? FileManager.default.removeItem(atPath: settings)
        }
        XCTAssertEqual(FileManager.default.fileExists(atPath: settings), savedSettings)
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath("/"))

        window.show()
        window.bringToFront()
        NotificationCenter.default.post(name: .manageWorktrees, object: nil)
        TestWait.until("the sheet") { !elements(L10n.Worktrees.create).isEmpty }
        _ = elements(L10n.Worktrees.create).first?.accessibilityPerformPress()
        TestWait.until("the form") { !elements(L10n.Worktrees.createAndOpen).isEmpty }
        window.settle(1)
    }

    private func create() throws {
        let sheet = try XCTUnwrap(window.sheet)
        let field = try XCTUnwrap(fields(in: try XCTUnwrap(sheet.contentView)).first { $0.placeholderString == "feature/my-branch" })
        XCTAssertTrue(sheet.makeFirstResponder(field))
        field.currentEditor()?.insertText("feature")
        window.settle(0.3)
        let button = try XCTUnwrap(elements(L10n.Worktrees.createAndOpen).first)
        XCTAssertTrue(button.isAccessibilityEnabled(), "the branch's name never arrived")
        _ = button.accessibilityPerformPress()
    }

    /// From now on Harn fails as it does on a full disk.
    private func breakHarn() throws {
        let program = window.directory.appendingPathComponent("broken-harn")
        try "#!/bin/sh\necho 'error: the disk is full' >&2\nexit 1\n".write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        setenv("BURIN_HARN_BINARY", program.path, 1)
    }

    private func elements(_ label: String) -> [NSAccessibilityProtocol] {
        guard let content = window.sheet?.contentView else { return [] }
        content.layoutSubtreeIfNeeded()
        return AccessibilityProbe.elements(label, in: content)
    }

    /// The words on both sides of the button, as far as the sheet shows them.
    private func texts() -> [String] {
        guard let sheet = window.sheet, let content = sheet.contentView,
              let button = elements(L10n.Worktrees.createAndOpen).first else { return [] }
        return AccessibilityProbe.texts(
            in: content, inside: button.accessibilityFrame().insetBy(dx: -600, dy: -60).intersection(sheet.frame)
        )
    }

    private func scrollers(in view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollers)
    }

    private func textViews(in view: NSView) -> [NSTextView] {
        ((view as? NSTextView).map { [$0] } ?? []) + view.subviews.flatMap(textViews)
    }

    private func fields(in view: NSView) -> [NSTextField] {
        ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields)
    }

    private func git(_ arguments: String..., in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments)")
    }
}
