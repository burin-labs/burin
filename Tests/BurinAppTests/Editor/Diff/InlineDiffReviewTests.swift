import XCTest
import BurinCore
@testable import BurinApp

final class InlineDiffReviewTests: XCTestCase {

    // MARK: - PendingEdit Hunk Status

    func testPendingEditPendingHunkCount() {
        var edit = PendingEdit(
            filePath: "/tmp/test.swift",
            oldContent: "aaa\nbbb\nccc",
            newContent: "aaa\nBBB\nccc",
            toolName: "edit_file", writer: .person()
        )
        edit.initializeHunkStatuses()

        XCTAssertEqual(edit.pendingHunkCount, edit.hunks.count)

        // Accept first hunk
        if !edit.hunkStatuses.isEmpty {
            edit.hunkStatuses[0].status = .accepted
        }
        XCTAssertEqual(edit.pendingHunkCount, edit.hunks.count - 1)
    }

    func testPendingEditTotalStats() {
        let edit = PendingEdit(
            filePath: "/tmp/test.swift",
            oldContent: "line1\nline2\nline3",
            newContent: "line1\nnewA\nnewB\nline3",
            toolName: "edit_file", writer: .person()
        )

        // Should have 1 deletion (line2) and 2 additions (newA, newB)
        XCTAssertEqual(edit.totalDeletions, 1)
        XCTAssertEqual(edit.totalAdditions, 2)
    }

    // MARK: - PendingEditsManager Per-Hunk Operations

    @MainActor
    func testAddPendingEditInitializesHunks() async {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()

        manager.addPendingEdit(
            filePath: "/tmp/test_hunks.swift",
            oldContent: "a\nb\nc",
            newContent: "a\nB\nc",
            toolName: "edit_file", writer: .person()
        )

        XCTAssertEqual(manager.pendingEdits.count, 1)
        let edit = manager.pendingEdits[0]
        XCTAssertFalse(edit.hunkStatuses.isEmpty, "Hunk statuses should be initialized")
        XCTAssertTrue(edit.hunkStatuses.allSatisfy { $0.status == .pending })

        // Cleanup
        manager.pendingEdits.removeAll()
    }

    @MainActor
    func testAcceptAllMarksHunksAsAccepted() async {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()

        // Hermetic path under a unique temp subdir: acceptAll() emits a review
        // decision through ProjectArtifactStore, and a literal `/tmp` path would
        // latch onto any ambient temp-root `.burin` scratch (see #4417). A file
        // under our own UUID dir resolves to no project root, so nothing leaks.
        let scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-inline-diff-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)

        let file = scratchDir.appendingPathComponent("test_accept_all_hunks.swift")
        try? "a\nB\nc".write(to: file, atomically: true, encoding: .utf8)
        manager.addPendingEdit(
            filePath: file.path,
            oldContent: "a\nb\nc",
            newContent: "a\nB\nc",
            toolName: "edit_file", writer: .person()
        )

        manager.acceptAll()

        let edit = manager.pendingEdits[0]
        XCTAssertEqual(edit.status, .accepted)
        XCTAssertTrue(edit.hunkStatuses.allSatisfy { $0.status == .accepted }, "All hunks should be accepted")

        // Cleanup — remove only our own UUID scratch dir (guarded).
        manager.pendingEdits.removeAll()
        if scratchDir.lastPathComponent.hasPrefix("burin-inline-diff-") {
            try? FileManager.default.removeItem(at: scratchDir)
        }
    }

    @MainActor
    func testRejectAllMarksHunksAsRejected() async {
        let manager = PendingEditsManager.shared
        manager.pendingEdits.removeAll()

        // Hermetic path under a unique temp subdir (see #4417): rejectAll() emits
        // a review decision through ProjectArtifactStore; a literal `/tmp` path
        // would latch onto an ambient temp-root `.burin`.
        let scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-inline-diff-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)

        let file = scratchDir.appendingPathComponent("test_reject_all_hunks.swift")
        try? "a\nB\nc".write(to: file, atomically: true, encoding: .utf8)
        manager.addPendingEdit(
            filePath: file.path,
            oldContent: "a\nb\nc",
            newContent: "a\nB\nc",
            toolName: "edit_file", writer: .person()
        )

        manager.rejectAll()

        let edit = manager.pendingEdits[0]
        XCTAssertEqual(edit.status, .rejected)
        XCTAssertTrue(edit.hunkStatuses.allSatisfy { $0.status == .rejected }, "All hunks should be rejected")

        // Cleanup — remove only our own UUID scratch dir (guarded).
        manager.pendingEdits.removeAll()
        if scratchDir.lastPathComponent.hasPrefix("burin-inline-diff-") {
            try? FileManager.default.removeItem(at: scratchDir)
        }
    }

    // MARK: - State Synchronization

    func testEditStatusReflectsHunkResolution() {
        var edit = PendingEdit(
            filePath: "/tmp/test.swift",
            oldContent: "a\nb\nc",
            newContent: "a\nB\nc",
            toolName: "edit_file", writer: .person()
        )
        edit.initializeHunkStatuses()

        // Initially pending
        XCTAssertEqual(edit.status, .pending)
        XCTAssertEqual(edit.pendingHunkCount, edit.hunkStatuses.count)

        // Mark all hunks rejected
        for i in edit.hunkStatuses.indices {
            edit.hunkStatuses[i].status = .rejected
        }
        XCTAssertEqual(edit.pendingHunkCount, 0)
    }

    // MARK: - DiffStats Utility

    func testDiffStatsSummary() {
        let summary = DiffStats.summary(
            oldText: "line1\nline2\nline3",
            newText: "line1\nnewA\nnewB\nline3",
            filePath: "/tmp/test.swift"
        )

        XCTAssertEqual(summary.additions, 2)
        XCTAssertEqual(summary.deletions, 1)
        XCTAssertEqual(summary.hunkCount, 1)
        XCTAssertEqual(summary.filePath, "/tmp/test.swift")
    }

    func testDiffStatsAggregateSummary() {
        struct Case {
            let name: String
            let changes: [FileChange]
            let expected: DiffStats.AggregateDiffSummary
        }
        let cases: [Case] = [
            Case(name: "empty", changes: [], expected: .init(totalAdditions: 0, totalDeletions: 0, totalHunks: 0)),
            Case(name: "unchanged", changes: [
                FileChange(filePath: "/tmp/same.swift", oldContent: "a", newContent: "a")
            ], expected: .init(totalAdditions: 0, totalDeletions: 0, totalHunks: 0)),
            Case(name: "two changed files", changes: [
                FileChange(filePath: "/tmp/a.swift", oldContent: "a", newContent: "b"),
                FileChange(filePath: "/tmp/b.swift", oldContent: "x\ny", newContent: "x\nz\nw")
            ], expected: .init(totalAdditions: 3, totalDeletions: 2, totalHunks: 2))
        ]

        for fixture in cases {
            let aggregate = DiffStats.aggregateSummary(changes: fixture.changes)
            XCTAssertEqual(aggregate.totalAdditions, fixture.expected.totalAdditions, fixture.name)
            XCTAssertEqual(aggregate.totalDeletions, fixture.expected.totalDeletions, fixture.name)
            XCTAssertEqual(aggregate.totalHunks, fixture.expected.totalHunks, fixture.name)
        }
    }
}
