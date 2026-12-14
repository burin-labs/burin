import Foundation
import XCTest
@testable import BurinCore
@testable import BurinApp

extension NativeNotebookAcceptanceTests {
    func testRepeatedTurnsInGitProjectKeepTheSessionStoreReadable() async throws {
        let project = try makeProject()
        try ".burin/\nnative-notebook-fixture.jsonl\n"
            .write(to: project.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        for arguments in [["init", "-q"], ["config", "core.excludesFile", "/dev/null"], ["add", "-A"],
                          ["-c", "user.name=Store probe", "-c", "user.email=store@burin.test",
                           "-c", "commit.gpgsign=false", "commit", "-qm", "base"]] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.arguments = arguments
            git.currentDirectoryURL = project
            try git.run()
            git.waitUntilExit()
            XCTAssertEqual(git.terminationStatus, 0)
        }
        FileHandle.standardError.write(Data("Session store probe project: \(project.path)\n".utf8))
        try ShardedMetadataStorage().save(DirectoryMetadataStore(), to: project.path)
        try "# Project policy deliberately leaves runtime state visible to Git.\n"
            .write(to: project.appendingPathComponent(".harn/.gitignore"), atomically: true, encoding: .utf8)
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        for turn in 1...4 {
            let expected = "turn \(turn)"
            try configureApprovedFixture(project: project, manager: manager, output: expected, question: false, verify: false)
            XCTAssertTrue(manager.startTurn("Write notes.txt with \(expected)", images: [], contentBlocks: []))
            try await waitUntil("Git project turn \(turn)", timeout: 240) { !manager.admittingTurn && !manager.isProcessing }
            XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("notes.txt"), encoding: .utf8), expected)
            XCTAssertFalse(manager.entries.contains { $0.text.contains("disk I/O error") || $0.text.contains("database disk image is malformed") })
            let messages = try HarnCanonicalSessionStore(projectRoot: project).listSessions()
            XCTAssertFalse(messages.isEmpty, "each turn must leave a readable canonical store")
            let git = Process()
            let listing = Pipe()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.arguments = ["ls-files", "--others", "--exclude-standard", "-z"]
            git.currentDirectoryURL = project
            git.standardOutput = listing
            try git.run()
            let listed = listing.fileHandleForReading.readDataToEndOfFile()
            git.waitUntilExit()
            XCTAssertEqual(git.terminationStatus, 0)
            let paths = try XCTUnwrap(String(data: listed, encoding: .utf8)).split(separator: "\0")
            XCTAssertTrue(paths.contains(".harn/session-store.sqlite"), "the live database must remain visible to Git")
            let integrity = Process()
            let output = Pipe()
            integrity.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            integrity.arguments = [project.appendingPathComponent(".harn/session-store.sqlite").path, "PRAGMA integrity_check"]
            integrity.standardOutput = output
            try integrity.run()
            let result = output.fileHandleForReading.readDataToEndOfFile()
            integrity.waitUntilExit()
            XCTAssertEqual(integrity.terminationStatus, 0)
            XCTAssertEqual(String(data: result, encoding: .utf8), "ok\n", "turn \(turn)")
        }
    }
}
