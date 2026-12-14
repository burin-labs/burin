@testable import BurinCore
import Foundation
import XCTest

final class PRMonitorHostPolicyTests: XCTestCase {
    func testPreparedWorktreeRejectsProjectRoot() throws {
        let project = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: project) }

        XCTAssertThrowsError(
            try PRMonitorHostPolicy.preparedWorktreePath(project.path, projectRoot: project.path)
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("worktree_path must stay under"))
        }
    }

    func testPreparedWorktreeRequiresPrepareReceipt() throws {
        let project = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: project) }
        let worktree = try managedWorktree(project: project, prNumber: 7)

        XCTAssertThrowsError(
            try PRMonitorHostPolicy.preparedWorktreePath(worktree.path, projectRoot: project.path)
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("prepared worktree policy missing"))
        }
    }

    func testPreparedWorktreeRejectsReceiptForDifferentProject() throws {
        let project = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: project) }
        let otherProject = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: otherProject) }
        let worktree = try managedWorktree(project: project, prNumber: 7)
        let receiptDirectory = worktree.appendingPathComponent(".burin")
        try FileManager.default.createDirectory(at: receiptDirectory, withIntermediateDirectories: true)
        let receipt = """
        {"schema_version":1,"head_ref":"feature/pr-7","project_root":"\(otherProject.path)"}
        """
        try receipt.write(
            to: receiptDirectory.appendingPathComponent("pr-monitor-policy.json"),
            atomically: true,
            encoding: .utf8
        )

        XCTAssertThrowsError(
            try PRMonitorHostPolicy.preparedWorktreePath(worktree.path, projectRoot: project.path)
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("different project root"))
        }
    }

    func testReceiptPinsPreparedHeadRef() throws {
        let project = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: project) }
        let worktree = try managedWorktree(project: project, prNumber: 7)

        try PRMonitorHostPolicy.writeReceipt(
            worktreePath: worktree.path,
            projectRoot: project.path,
            headRef: "feature/pr-7"
        )
        let data = try Data(contentsOf: worktree.appendingPathComponent(".burin/pr-monitor-policy.json"))
        let encoded = try XCTUnwrap(String(bytes: data, encoding: .utf8))
        XCTAssertTrue(encoded.contains("\"head_ref\""))
        XCTAssertFalse(encoded.contains("\"headRef\""))

        let receipt = try PRMonitorHostPolicy.readReceipt(worktreePath: worktree.path)

        XCTAssertEqual(receipt.schemaVersion, 1)
        XCTAssertEqual(receipt.headRef, "feature/pr-7")
        XCTAssertEqual(receipt.projectRoot, project.path)
        XCTAssertNoThrow(
            try PRMonitorHostPolicy.preparedWorktreePath(worktree.path, projectRoot: project.path)
        )
    }

    func testHeadRefValidationAcceptsBranchesAndRejectsRefspecTargets() {
        XCTAssertNoThrow(try PRMonitorHostPolicy.validateHeadRef("feature/pr-monitor"))
        XCTAssertNoThrow(try PRMonitorHostPolicy.validateHeadRef("修正/pr-monitor"))

        for headRef in [
            "",
            "HEAD",
            "@",
            "main:other",
            "../main",
            "feature/.hidden",
            "feature/topic.lock",
            "bad branch",
            "bad@{1}",
            "bad\u{0007}branch"
        ] {
            XCTAssertThrowsError(try PRMonitorHostPolicy.validateHeadRef(headRef), "\(headRef) must fail")
        }
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pr-monitor-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func managedWorktree(project: URL, prNumber: Int) throws -> URL {
        let worktree = project
            .appendingPathComponent(".burin/worktrees/pr-monitor")
            .appendingPathComponent("pr-\(prNumber)")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        return worktree
    }
}
