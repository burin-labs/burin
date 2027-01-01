import AcceptanceSupport
import AppKit
import BurinCore
import XCTest
@testable import BurinApp

/// Agent mode has no place for the question about text a crash left. It must
/// come when the person leaves that mode, unless another window has settled it.
@MainActor
final class AgentModeRecoveryTests: XCTestCase {
    private var window: MountedEditorWindow!
    private var savedMode: Any?
    private let agentMode = SettingsRegistry.agentModeEnabled.key
    private var project: String { window.directory.path }

    override func setUp() async throws {
        savedMode = UserDefaults.standard.object(forKey: agentMode)
        UserDefaults.standard.set(true, forKey: agentMode)
    }

    override func tearDown() async throws {
        if let window {
            CrashCopies.shared.discard(await CrashCopies.shared.left(in: project))
            CrashCopies.shared.finish()
            window.close()
        }
        window = nil
        UserDefaults.standard.set(savedMode, forKey: agentMode)
    }

    func testTheQuestionComesWhenThePersonLeavesAgentMode() throws {
        try openWithACopyLeft()
        XCTAssertFalse(isAsking, "agent mode asks nothing")
        leaveAgentMode()
        TestWait.until("the question") { self.isAsking }
        XCTAssertEqual(copiesLeft().map(\.cachedContent), ["typed"], "the copy waits for an answer")
    }

    func testAQuestionAnotherWindowSettledDoesNotCome() throws {
        try openWithACopyLeft()
        CrashCopies.shared.discard(copiesLeft())
        window.settle(0.3)
        leaveAgentMode()
        window.settle(2)
        XCTAssertFalse(isAsking, "the question was already answered")
    }

    /// SwiftUI shows it in a window of its own, which isn't this window's `attachedSheet`.
    private var isAsking: Bool {
        NSApp.windows.contains { asking in
            guard asking.isVisible, let content = asking.contentView else { return false }
            return !AccessibilityProbe.elements(String(localized: "Select All"), in: content).isEmpty
        }
    }

    private func openWithACopyLeft() throws {
        AccessibilityProbe.enable()
        window = try MountedEditorWindow(files: ["a.txt": "saved"]) { directory in
            let document = DocumentModel(filePath: directory.appendingPathComponent("a.txt").path)
            document.projects = [directory.path]
            document.change(to: "typed", basedOn: "saved")
            // As an earlier run of Burin would have left it.
            let earlier = CrashCopies(folder: URL(fileURLWithPath: BurinPlatformPaths.burinFile("recovery/unsaved")))
            earlier.update([document])
            earlier.finish()
            document.discardEdits()
        }
        // A sheet then opens beside every screen too.
        window.takePresses()
        XCTAssertTrue(window.wait { self.window.fileSystem.rootPath == self.project }, "the project never opened")
        window.settle(3)
        XCTAssertEqual(copiesLeft().count, 1)
    }

    private func leaveAgentMode() {
        UserDefaults.standard.set(false, forKey: agentMode)
        NotificationCenter.default.post(name: .toggleAgentMode, object: nil)
    }

    private func copiesLeft() -> [RecoverableFile] {
        let read = expectation(description: "the copies are read")
        var files: [RecoverableFile] = []
        Task {
            files = await CrashCopies.shared.left(in: project)
            read.fulfill()
        }
        wait(for: [read], timeout: 30)
        return files
    }
}
