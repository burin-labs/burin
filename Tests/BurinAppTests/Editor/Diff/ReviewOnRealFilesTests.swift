import XCTest
@testable import BurinApp
@testable import BurinCore

/// The agent's changes go through the app's own write functions to a real file,
/// the answer ends, and the review decides. Only the file counts.
@MainActor
final class ReviewOnRealFilesTests: XCTestCase {
    private var folder = ""
    private var chat: ConversationManager!
    private var review: PendingEditsManager { .shared }
    private let text = (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n"

    override func setUp() async throws {
        folder = NSTemporaryDirectory() + "burin-review-files-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let (folder, style) = (folder, review.diffReviewStyle)
        review.pendingEdits = []
        review.diffReviewStyle = .inline
        chat = ConversationManager()
        chat.projectRoot = folder
        let tools = ToolExecutor(projectRoot: folder)
        tools.trashHandler = { try FileManager.default.removeItem(at: $0); return nil }
        chat.toolExecutor = tools
        addTeardownBlock { @MainActor in
            PendingEditsManager.shared.pendingEdits = []
            PendingEditsManager.shared.diffReviewStyle = style
            try? FileManager.default.removeItem(atPath: folder)
        }
    }

    func testRejectingAnEditAtTheTop() throws {
        try write(text)
        try agentEdits("line 1\n", to: "first\n")
        chat.finalizeAgentRun()
        review.rejectAll()
        XCTAssertEqual(file, text)
    }

    func testRejectingAnEditInTheMiddle() throws {
        try write(text)
        try agentEdits("line 10\n", to: "ten\nand more\n")
        chat.finalizeAgentRun()
        review.rejectAll()
        XCTAssertEqual(file, text)
    }

    func testRejectingOneOfTwoChanges() throws {
        for rejected in [0, 1] {
            try write(text)
            try agentEdits(["line 2\n": "two\n", "line 17\n": "seventeen\n"])
            chat.finalizeAgentRun()
            let edit = try XCTUnwrap(review.pendingEdits.first { $0.status == .pending })
            XCTAssertEqual(edit.hunks.count, 2)
            review.rejectHunk(editId: edit.id, hunkIndex: rejected)
            review.acceptHunk(editId: edit.id, hunkIndex: 1 - rejected)
            let kept = rejected == 0 ? ("line 17\n", "seventeen\n") : ("line 2\n", "two\n")
            XCTAssertEqual(file, text.replacingOccurrences(of: kept.0, with: kept.1), "rejected \(rejected)")
            nextAnswer()
        }
    }

    func testRejectingANewFile() throws {
        try agentWrites("new\n")
        chat.finalizeAgentRun()
        review.rejectAll()
        XCTAssertNil(file)
    }

    func testRejectingADeletion() throws {
        try write(text)
        let (message, failed) = chat.toolExecutor!.deleteFile(["path": "a.txt"])
        XCTAssertFalse(failed, message)
        XCTAssertNil(file)
        chat.finalizeAgentRun()
        review.rejectAll()
        XCTAssertEqual(file, text)
    }

    func testRejectingTwoEditsOfOneFile() throws {
        try write(text)
        try agentEdits("line 3\n", to: "three\n")
        try agentEdits("line 15\n", to: "fifteen\n")
        chat.finalizeAgentRun()
        review.rejectAll()
        XCTAssertEqual(file, text)
    }

    func testAcceptingAFileKeepsAllItsEdits() throws {
        try write(text)
        try agentEdits("line 3\n", to: "three\n")
        try agentEdits("line 15\n", to: "fifteen\n")
        let left = file
        chat.finalizeAgentRun()
        review.acceptEdit(id: try XCTUnwrap(review.pendingEdits.first).id)
        XCTAssertEqual(file, left)
    }

    /// Someone else's text is newer than the agent's, whatever the answer is.
    func testAFileChangedSinceIsLeftAlone() throws {
        for decide in [review.rejectEdit, review.acceptEdit] {
            try write(text)
            try agentEdits("line 10\n", to: "ten\n")
            chat.finalizeAgentRun()
            try write("mine\n")
            decide(try XCTUnwrap(review.pendingEdits.first { $0.status == .pending }).id)
            XCTAssertEqual(file, "mine\n")
            nextAnswer()
        }
    }

    func testANewFileChangedSinceIsNotRemoved() throws {
        try agentWrites("new\n")
        chat.finalizeAgentRun()
        try write("new\nand mine\n")
        review.rejectAll()
        XCTAssertEqual(file, "new\nand mine\n")
    }

    func testAFilePutBackAfterADeletionIsLeftAlone() throws {
        try write(text)
        _ = chat.toolExecutor!.deleteFile(["path": "a.txt"])
        chat.finalizeAgentRun()
        try write("mine\n")
        review.rejectAll()
        XCTAssertEqual(file, "mine\n")
    }

    /// The default keeps edits without asking, and the editor offers Undo.
    func testUndoingKeptEdits() throws {
        review.diffReviewStyle = .automatic
        try write(text)
        try agentEdits("line 3\n", to: "three\n")
        try agentEdits("line 15\n", to: "fifteen\n")
        chat.finalizeAgentRun()
        undoKept()
        XCTAssertEqual(file, text)
    }

    func testUndoLeavesAFileChangedSinceAlone() throws {
        review.diffReviewStyle = .automatic
        try write(text)
        try agentEdits("line 3\n", to: "three\n")
        chat.finalizeAgentRun()
        try write("mine\n")
        undoKept()
        XCTAssertEqual(file, "mine\n")
    }

    // MARK: - The /undo command

    func testTheUndoCommandTakesBackTwoEditsOfOneFile() throws {
        try write(text)
        try agentEdits("line 3\n", to: "three\n")
        try agentEdits("line 15\n", to: "fifteen\n")
        chat.finalizeAgentRun()
        chat.undoLastEdits()
        XCTAssertEqual(file, text)
    }

    func testTheUndoCommandRemovesANewFile() throws {
        try agentWrites("new\n")
        chat.finalizeAgentRun()
        chat.undoLastEdits()
        XCTAssertNil(file)
    }

    func testTheUndoCommandLeavesAFileChangedSinceAlone() throws {
        try write(text)
        try agentEdits("line 3\n", to: "three\n")
        chat.finalizeAgentRun()
        try write("mine\n")
        chat.undoLastEdits()
        XCTAssertEqual(file, "mine\n")
    }

    // MARK: - Helpers

    private var path: String { folder + "/a.txt" }
    private var file: String? { try? String(contentsOfFile: path, encoding: .utf8) }
    private func write(_ text: String) throws { try text.write(toFile: path, atomically: true, encoding: .utf8) }

    /// What the bar above the editor does for the open file.
    private func undoKept() {
        for edit in review.pendingEdits.reversed() where edit.keptWithoutReview { review.rejectEdit(id: edit.id) }
    }

    private func nextAnswer() {
        review.pendingEdits = []
        chat.toolExecutor?.changedFiles = []
    }

    private func agentWrites(_ content: String) throws {
        let (message, failed) = chat.toolExecutor!.writeFile(["path": "a.txt", "content": content])
        XCTAssertFalse(failed, message)
    }

    private func agentEdits(_ old: String, to new: String) throws { try agentEdits([old: new]) }

    /// Harn sends an edit as the whole new text, with a hash of the text it read.
    private func agentEdits(_ edits: [String: String]) throws {
        let before = try XCTUnwrap(file)
        let after = edits.reduce(before) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
        XCTAssertNotEqual(after, before)
        let outcome = chat.toolExecutor!.compareSwapText([
            "path": "a.txt", "content": after, "expected_hash": CoreToolExecutor.contentHashLabel(Data(before.utf8))
        ])
        XCTAssertEqual(outcome.disposition, .applied, outcome.message)
        XCTAssertEqual(file, after)
    }
}
