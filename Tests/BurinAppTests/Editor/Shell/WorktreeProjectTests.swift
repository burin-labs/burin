import AcceptanceSupport
import BurinCore
import XCTest
@testable import BurinApp

/// The agent is told when the project is a linked git worktree, whichever mode
/// the window is in.
@MainActor
final class WorktreeProjectTests: XCTestCase {
    private var window: MountedEditorWindow!
    private var repository: URL!

    override func tearDown() async throws {
        window?.close()
        window = nil
        if let repository { try? FileManager.default.removeItem(at: repository) }
    }

    func testTheEditorFindsTheWorktree() throws { try checkWorktree(inAgentMode: false) }
    func testAgentModeFindsTheWorktree() throws { try checkWorktree(inAgentMode: true) }

    private func checkWorktree(inAgentMode isAgentMode: Bool) throws {
        let key = SettingsRegistry.agentModeEnabled.key
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(isAgentMode, forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }

        repository = FileManager.default.temporaryDirectory
            .appendingPathComponent("Repository-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "First")
        window = try MountedEditorWindow { directory in
            try self.git("worktree", "add", "-q", "-b", "feature", directory.path)
        }

        let conversation = window.services.conversation
        TestWait.until("the worktree") { conversation.worktreeInfo != nil }
        XCTAssertEqual(conversation.worktreeInfo, WorktreeContext(
            isWorktree: true, mainRepoPath: repository.path, baseBranch: "main", worktreeBranch: "feature"
        ))
    }

    private func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repository.path] + arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments)")
    }
}
