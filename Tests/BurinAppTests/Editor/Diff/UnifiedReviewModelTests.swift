import Foundation
import Darwin
import Dispatch
import XCTest
import BurinCore
import BurinServices
@testable import BurinApp

/// Tests for the single review model behind the unified agent-edit review
/// surface (#1471): disk-state enforcement on accept/reject, partial hunk
/// merges, inline-edit overrides, and the structured decision log.
final class UnifiedReviewModelTests: XCTestCase {

    private func makeTempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "burin-review-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Default keeps edits; an explicit review choice survives

    /// A fresh install keeps agent edits without a banner; someone who stored
    /// `inline` or `modal` still gets the hold. Falsifier: default to `.inline`,
    /// or drop a stored case, and this fails.
    @MainActor
    func testFreshInstallKeepsEditsAndStoredReviewChoiceSurvives() throws {
        XCTAssertEqual(DiffReviewStyle.persisted(nil), .automatic)
        XCTAssertEqual(DiffReviewStyle.persisted("inline"), .inline)
        XCTAssertEqual(DiffReviewStyle.persisted("modal"), .modal)
        XCTAssertFalse(DiffReviewStyle.automatic.holdsEditsForReview)

        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        defer { manager.pendingEdits.removeAll() }
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/kept.swift"
        try "line1\nCHANGED".write(toFile: path, atomically: true, encoding: .utf8)

        manager.add(PendingEdit(filePath: path, oldContent: "line1\nline2", newContent: "line1\nCHANGED", toolName: "edit", writer: .assistant(roots: [dir])), kept: true)

        XCTAssertFalse(manager.hasPendingEdits, "a kept edit must not raise the pending banner or status-bar count")
        XCTAssertEqual(manager.pendingEdits.first?.status, .accepted)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "line1\nCHANGED")

        // The editor bar's Undo on a kept edit restores the pre-edit file.
        manager.rejectEdit(id: manager.pendingEdits[0].id)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "line1\nline2")
    }

    // MARK: - Reject reverts applied edits

    @MainActor
    func testRejectRevertsAppliedExistingFile() async throws {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let path = dir + "/a.swift"
        let old = "line1\nline2\nline3"
        let new = "line1\nCHANGED\nline3"
        // Simulate the default flow: the edit is already applied on disk.
        try new.write(toFile: path, atomically: true, encoding: .utf8)

        manager.addPendingEdit(filePath: path, oldContent: old, newContent: new, toolName: "write_file", writer: .assistant(roots: [dir]), existedBefore: true)
        manager.rejectEdit(id: manager.pendingEdits[0].id)

        let disk = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(disk, old, "Rejecting an applied edit must revert the file to its original content")
        manager.pendingEdits.removeAll()
    }

    @MainActor
    func testRejectDeletesAppliedNewFile() async throws {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let path = dir + "/created.swift"
        let new = "brand new\ncontent"
        try new.write(toFile: path, atomically: true, encoding: .utf8)

        manager.addPendingEdit(filePath: path, oldContent: "", newContent: new, toolName: "write_file", writer: .assistant(roots: [dir]), existedBefore: false)
        manager.rejectEdit(id: manager.pendingEdits[0].id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "Rejecting a newly-created file must remove it, not leave it empty")
        manager.pendingEdits.removeAll()
    }

    // MARK: - Accept keeps content

    @MainActor
    func testAcceptKeepsProposedContent() async throws {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let path = dir + "/accept.swift"
        let old = "original"
        try "proposed".write(toFile: path, atomically: true, encoding: .utf8)

        manager.addPendingEdit(filePath: path, oldContent: old, newContent: "proposed", toolName: "write_file", writer: .assistant(roots: [dir]), existedBefore: true)
        manager.acceptEdit(id: manager.pendingEdits[0].id)

        let disk = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(disk, "proposed")
        XCTAssertEqual(manager.pendingEdits[0].status, .accepted)
        manager.pendingEdits.removeAll()
    }

    @MainActor
    func testAcceptPersistsDecisionThroughPortableService() async throws {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        defer { manager.pendingEdits.removeAll() }
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir + "/.git", withIntermediateDirectories: true)
        try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: dir)
        let logPath = dir + "/.burin/review-decisions.jsonl"
        try "".write(toFile: logPath, atomically: true, encoding: .utf8)
        let descriptor = open(logPath, O_EVTONLY)
        guard descriptor >= 0 else { return XCTFail("Could not observe the decision log") }
        let written = expectation(description: "Native Accept writes its review decision")
        let delivered = MutexBox(initialState: false)
        let observation = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: .write,
            queue: .global()
        )
        observation.setEventHandler { @Sendable in
            let first = delivered.withLock { seen in
                if seen { return false }
                seen = true
                return true
            }
            if first { written.fulfill() }
        }
        observation.setCancelHandler { @Sendable in close(descriptor) }
        observation.resume()
        defer { observation.cancel() }

        let path = dir + "/accept.swift"
        try "proposed".write(toFile: path, atomically: true, encoding: .utf8)
        manager.addPendingEdit(filePath: path, oldContent: "original", newContent: "proposed", toolName: "write_file", writer: .assistant(roots: [dir]), existedBefore: true)
        manager.acceptEdit(id: manager.pendingEdits[0].id)
        await fulfillment(of: [written], timeout: 10)

        let records = await ReviewDecisionLog.shared.recentDecisions(projectRoot: dir)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "proposed")
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.filePath, "accept.swift")
        XCTAssertEqual(records.first?.toolName, "write_file")
        XCTAssertEqual(records.first?.decision, .accepted)
        XCTAssertEqual(records.first?.acceptedHunks, manager.pendingEdits[0].acceptedHunkCount)
    }

    @MainActor
    func testAcceptingDeletionRemovesFile() async throws {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let path = dir + "/doomed.swift"
        // delete_file trashes the file during the turn; the review then
        // confirms the deletion. Accepting must not resurrect it as empty.
        manager.addPendingEdit(filePath: path, oldContent: "to be deleted", newContent: "", toolName: "delete_file", writer: .assistant(roots: [dir]), existedBefore: true)
        manager.acceptEdit(id: manager.pendingEdits[0].id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "Accepting a deletion keeps the file gone")
        manager.pendingEdits.removeAll()
    }

    @MainActor
    func testRejectingDeletionRestoresFile() async throws {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let path = dir + "/saved.swift"
        manager.addPendingEdit(filePath: path, oldContent: "keep me", newContent: "", toolName: "delete_file", writer: .assistant(roots: [dir]), existedBefore: true)
        manager.rejectEdit(id: manager.pendingEdits[0].id)

        let disk = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(disk, "keep me", "Rejecting a deletion restores the original content")
        manager.pendingEdits.removeAll()
    }

    @MainActor
    func testAcceptingEmptyTruncationKeepsEmptyFile() async throws {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let path = dir + "/truncated.swift"
        try "".write(toFile: path, atomically: true, encoding: .utf8)
        manager.addPendingEdit(filePath: path, oldContent: "had content", newContent: "", toolName: "write_file", writer: .assistant(roots: [dir]), existedBefore: true)
        manager.acceptEdit(id: manager.pendingEdits[0].id)

        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "An accepted empty write_file is a truncation, not a deletion")
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "")
        manager.pendingEdits.removeAll()
    }

    /// A link put there after the edit must not be followed by the review.
    @MainActor
    func testReviewingAnAssistantsEditDoesNotFollowALink() throws {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        defer { manager.pendingEdits.removeAll() }
        let (dir, outside) = (try makeTempDir(), try makeTempDir())
        defer { for folder in [dir, outside] { try? FileManager.default.removeItem(atPath: folder) } }
        let secret = outside + "/a.swift"
        try "secret".write(toFile: secret, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: dir + "/file.swift", withDestinationPath: secret)
        try FileManager.default.createSymbolicLink(atPath: dir + "/folder", withDestinationPath: outside)

        for name in ["file.swift", "folder/a.swift"] {
            for existedBefore in [true, false] {
                manager.addPendingEdit(
                    filePath: dir + "/" + name, oldContent: existedBefore ? "old" : "", newContent: "new",
                    toolName: "write_file", writer: .assistant(roots: [dir]), existedBefore: existedBefore
                )
                manager.rejectEdit(id: try XCTUnwrap(manager.pendingEdits.last).id)
                XCTAssertEqual(try? String(contentsOfFile: secret, encoding: .utf8), "secret", name)
            }
        }
    }

    // MARK: - Inline edit override

    @MainActor
    func testInlineEditAppliedOnAccept() async throws {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let path = dir + "/edited.swift"
        try "agent version".write(toFile: path, atomically: true, encoding: .utf8)

        manager.addPendingEdit(filePath: path, oldContent: "original", newContent: "agent version", toolName: "write_file", writer: .assistant(roots: [dir]), existedBefore: true)
        let id = manager.pendingEdits[0].id
        manager.setEditedContent(editId: id, content: "human adjusted version")
        XCTAssertTrue(manager.pendingEdits[0].isEdited)

        manager.acceptEdit(id: id)
        let disk = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(disk, "human adjusted version", "Accepting an inline-edited change applies the human's version")
        manager.pendingEdits.removeAll()
    }

    @MainActor
    func testSettingEditedContentEqualToProposalClearsOverride() async throws {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        manager.addPendingEdit(filePath: "/tmp/none.swift", oldContent: "a", newContent: "b", toolName: "write_file", writer: .person())
        let id = manager.pendingEdits[0].id
        manager.setEditedContent(editId: id, content: "b")
        XCTAssertFalse(manager.pendingEdits[0].isEdited, "Editing back to the proposal is not a real edit")
        manager.pendingEdits.removeAll()
    }

    // MARK: - Partial hunk merge

    @MainActor
    func testPartialHunkAcceptMergesOnDisk() async throws {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        // Two changes far enough apart to form two distinct hunks.
        var oldLines: [String] = []
        var newLines: [String] = []
        for i in 0..<20 {
            oldLines.append("line \(i)")
            switch i {
            case 2: newLines.append("CHANGE_TWO")
            case 17: newLines.append("CHANGE_SEVENTEEN")
            default: newLines.append("line \(i)")
            }
        }
        let old = oldLines.joined(separator: "\n")
        let new = newLines.joined(separator: "\n")
        let path = dir + "/partial.swift"
        try new.write(toFile: path, atomically: true, encoding: .utf8)

        manager.addPendingEdit(filePath: path, oldContent: old, newContent: new, toolName: "write_file", writer: .assistant(roots: [dir]), existedBefore: true)
        let edit = manager.pendingEdits[0]
        XCTAssertEqual(edit.hunks.count, 2, "Two distant changes should form two hunks")

        manager.acceptHunk(editId: edit.id, hunkIndex: 0)
        manager.rejectHunk(editId: edit.id, hunkIndex: 1)

        let disk = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(disk.contains("CHANGE_TWO"), "Accepted hunk should be applied")
        XCTAssertFalse(disk.contains("CHANGE_SEVENTEEN"), "Rejected hunk should be reverted")
        XCTAssertTrue(disk.contains("line 17"), "Rejected hunk's original line should be restored")
        XCTAssertEqual(manager.pendingEdits[0].status, .accepted)
        manager.pendingEdits.removeAll()
    }

}
