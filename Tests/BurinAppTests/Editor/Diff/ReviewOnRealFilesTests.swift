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

    /// Someone else's text is newer than the agent's.
    func testAFileChangedSinceIsLeftAlone() throws {
        try write(text)
        try agentEdits("line 10\n", to: "ten\n")
        chat.finalizeAgentRun()
        try write("mine\n")
        review.rejectAll()
        XCTAssertEqual(file, "mine\n")
        let left = try XCTUnwrap(review.pendingEdits.first)
        XCTAssertEqual(left.status, .pending)
        XCTAssertEqual(left.refusal, L10n.AgentDiff.changedSince("a.txt"))
        XCTAssertEqual(left.pendingHunkCount, left.hunkStatuses.count)
    }

    /// The run was stopped, and the pane shows another chat or project before it has ended.
    func testAStoppedRunsChangesStayWithTheirProject() throws {
        try write(text)
        try agentEdits("line 3\n", to: "three\n")
        chat.finalizeAgentRun()
        try agentEdits("line 10\n", to: "ten\n")
        let (run, root, owner) = (chat.toolExecutor, chat.projectRoot, chat.draftConversationID)
        let other = folder + "/other"
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        try text.write(toFile: other + "/a.txt", atomically: true, encoding: .utf8)
        chat.leaveChat()
        chat.projectRoot = other
        chat.toolExecutor = ToolExecutor(projectRoot: other)
        let rows = chat.entries.count
        chat.reviewLeftovers(of: run, in: root, chat: owner)
        XCTAssertEqual(review.pendingEdits.map(\.filePath), [folder + "/a.txt"])
        XCTAssertTrue(chat.lastEditBatch.isEmpty)
        XCTAssertEqual(chat.entries.count, rows)
        review.rejectAll()
        XCTAssertEqual(file, text)
        XCTAssertEqual(try String(contentsOfFile: other + "/a.txt", encoding: .utf8), text)
    }

    /// In the window style the window comes up by itself, but never over something else.
    func testTheReviewWindowComesUpOnlyAfterStopItself() throws {
        review.diffReviewStyle = .modal
        let endings: [(name: String, opens: Bool, end: () -> Void)] = [
            ("Stop", true, { self.chat.stopAndReview() }),
            ("closing the pane", false, { self.chat.cancelCurrentOperation() }),
            ("Stop, then a new message", false, {
                self.chat.stopAndReview()
                self.chat.executionGeneration = UUID()
            }),
            ("Stop, then another chat", false, {
                self.chat.stopAndReview()
                self.chat.leaveChat()
            })
        ]
        for ending in endings {
            try write(text)
            try agentEdits("line 10\n", to: "ten\n")
            let owner = chat.draftConversationID
            ending.end()
            chat.reviewLeftovers(of: chat.toolExecutor, in: folder, chat: owner)
            XCTAssertTrue(review.hasPendingEdits, ending.name)
            XCTAssertEqual(chat.showDiffReview, ending.opens, ending.name)
            chat.showDiffReview = false
            nextAnswer()
        }
    }

    /// Accepting means leaving it as it is, with the person's own edit in it.
    func testAcceptingAFileChangedSinceNeedsNoWarning() throws {
        try write(text)
        try agentEdits("line 10\n", to: "ten\n")
        chat.finalizeAgentRun()
        try write("mine\n")
        review.rejectAll()
        XCTAssertNotNil(review.pendingEdits.first?.refusal)
        review.acceptAll()
        XCTAssertEqual(file, "mine\n")
        XCTAssertFalse(review.hasPendingEdits)
        XCTAssertNil(review.pendingEdits.first?.refusal)
        review.clearResolved()
        XCTAssertTrue(review.pendingEdits.isEmpty)
    }

    func testAcceptingOneOfTwoChangesLeavesAFileChangedSinceAlone() throws {
        try write(text)
        try agentEdits(["line 2\n": "two\n", "line 17\n": "seventeen\n"])
        chat.finalizeAgentRun()
        try write("mine\n")
        let edit = try XCTUnwrap(review.pendingEdits.first)
        review.acceptHunk(editId: edit.id, hunkIndex: 0)
        review.rejectHunk(editId: edit.id, hunkIndex: 1)
        XCTAssertEqual(file, "mine\n")
        XCTAssertNotNil(review.pendingEdits.first?.refusal)
    }

    func testAHandEditedTextIsNotWrittenOverAFileChangedSince() throws {
        try write(text)
        try agentEdits("line 10\n", to: "ten\n")
        chat.finalizeAgentRun()
        try write("mine\n")
        let edit = try XCTUnwrap(review.pendingEdits.first)
        review.setEditedContent(editId: edit.id, content: "draft\n")
        review.acceptAll()
        XCTAssertEqual(file, "mine\n")
        XCTAssertEqual(review.pendingEdits.first?.editedContent, "draft\n")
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

    func testTheOtherFilesAreStillRejected() throws {
        for name in ["a.txt", "b.txt", "c.txt"] { try agentWrites("new\n", to: name) }
        chat.finalizeAgentRun()
        try "mine\n".write(toFile: folder + "/b.txt", atomically: true, encoding: .utf8)
        review.rejectAll()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasSuffix(".txt") }, ["b.txt"])
        XCTAssertEqual(review.pendingEdits.filter { $0.status == .pending }.map(\.fileName), ["b.txt"])
    }

    func testUnsavedTextInATabIsLeftAlone() throws {
        try write(text)
        try agentEdits("line 10\n", to: "ten\n")
        chat.finalizeAgentRun()
        let left = file
        let tab = OpenDocuments()
        let document = try tab.open(path)
        defer { tab.close(path) }
        document.change(to: document.content + "mine", basedOn: document.content)
        XCTAssertTrue(document.hasUnsavedChanges)
        review.rejectAll()
        XCTAssertEqual(file, left)
        XCTAssertNotNil(review.pendingEdits.first?.refusal)
    }

    /// The change in between is not the agent's, so neither text is right.
    func testAChangeBetweenTwoEditsIsLeftAlone() throws {
        try write(text)
        try agentEdits("line 3\n", to: "three\n")
        try write(try XCTUnwrap(file) + "mine\n")
        try agentEdits("line 15\n", to: "fifteen\n")
        let left = file
        chat.finalizeAgentRun()
        review.rejectAll()
        XCTAssertEqual(file, left)
        XCTAssertEqual(review.pendingEdits.count, 1)
    }

    func testTheBytesComeBackAsTheyWere() throws {
        let odd = "\u{FEFF}one\r\ntwo\r\ne\u{301}"
        try write(odd)
        try agentEdits("two", to: "2")
        chat.finalizeAgentRun()
        review.rejectAll()
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data(odd.utf8))
    }

    func testADeletedScriptCanRunAgain() throws {
        try write("#!/bin/sh\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        _ = chat.toolExecutor!.deleteFile(["path": "a.txt"])
        chat.finalizeAgentRun()
        review.rejectAll()
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: path))
    }

    func testADeletedPictureIsNotReplacedByAnEmptyFile() throws {
        try Data([0xFF, 0xD8, 0x00]).write(to: URL(fileURLWithPath: path))
        _ = chat.toolExecutor!.deleteFile(["path": "a.txt"])
        chat.finalizeAgentRun()
        review.rejectAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(review.pendingEdits.first?.refusal, L10n.AgentDiff.notText("a.txt"))
    }

    func testAnEmptyNewFileIsRemoved() throws {
        try agentWrites("")
        chat.finalizeAgentRun()
        review.rejectAll()
        XCTAssertNil(file)
    }

    // MARK: - More than one answer

    func testTheNextAnswerListsOnlyItsOwnChanges() throws {
        try write(text)
        try agentEdits("line 3\n", to: "three\n")
        chat.finalizeAgentRun()
        review.rejectAll()
        chat.finalizeAgentRun()
        XCTAssertTrue(review.pendingEdits.isEmpty)
    }

    func testAnUndecidedFileIsOneEntryAcrossAnswers() throws {
        try write(text)
        try agentEdits("line 3\n", to: "three\n")
        chat.finalizeAgentRun()
        try agentEdits("line 15\n", to: "fifteen\n")
        chat.finalizeAgentRun()
        XCTAssertEqual(review.pendingEdits.count, 1)
        review.rejectAll()
        XCTAssertEqual(file, text)
    }

    // MARK: - What Harn writes itself

    func testAFormattedFileCanBeRejected() throws {
        try write(text)
        try agentEdits("line 3\n", to: "three  \n")
        chat.toolExecutor!.keepForReview("a.txt", written: false)
        try write(try XCTUnwrap(file).replacingOccurrences(of: "three  ", with: "three"))
        chat.toolExecutor!.keepForReview("a.txt", written: true)
        chat.finalizeAgentRun()
        review.rejectAll()
        XCTAssertEqual(file, text)
    }

    func testARenamedFileIsNamedAndLeftAlone() throws {
        try write(text)
        chat.toolExecutor!.keepForReview("a.txt", written: true)
        chat.finalizeAgentRun()
        XCTAssertEqual(review.otherPaths, ["a.txt"])
        XCTAssertTrue(review.pendingEdits.isEmpty)
        XCTAssertEqual(chat.entries.last?.text, L10n.AgentDiff.otherFilesChanged(["a.txt"]))
        XCTAssertEqual(file, text)
    }

    /// A refused edit, a change by the person, a rename.
    func testARefusedEditLeavesNoOldTextBehind() throws {
        try write(text)
        let tools = chat.toolExecutor!
        try agentEdits("line 3\n", to: "three\n")
        for written in [false, true] { tools.keepForReview("a.txt", written: written) }
        try write("mine\n")
        tools.keepForReview("a.txt", written: true)
        chat.finalizeAgentRun()
        review.rejectAll()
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

    /// Undo and redo are about the files that /undo itself took back.
    func testTheUndoCommandAfterARejectedFile() throws {
        for name in ["a.txt", "b.txt"] { try agentWrites("new\n", to: name) }
        chat.finalizeAgentRun()
        review.rejectEdit(id: try XCTUnwrap(review.pendingEdits.first { $0.fileName == "a.txt" }).id)
        chat.undoLastEdits()
        XCTAssertNil(file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/b.txt"))
        chat.redoLastEdits()
        XCTAssertNil(file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder + "/b.txt"))
    }

    func testTheUndoCommandRemovesANewFile() throws {
        try agentWrites("new\n")
        chat.finalizeAgentRun()
        chat.undoLastEdits()
        XCTAssertNil(file)
        chat.redoLastEdits()
        XCTAssertEqual(file, "new\n")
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
    /// Reading with an encoding would drop a byte order mark.
    private var file: String? {
        (try? Data(contentsOf: URL(fileURLWithPath: path))).map { String(decoding: $0, as: UTF8.self) }
    }
    private func write(_ text: String) throws { try text.write(toFile: path, atomically: true, encoding: .utf8) }

    /// What the bar above the editor does for the open file.
    private func undoKept() {
        for edit in review.pendingEdits.reversed() where edit.keptWithoutReview { review.rejectEdit(id: edit.id) }
    }

    private func nextAnswer() {
        review.pendingEdits = []
    }

    private func agentWrites(_ content: String, to name: String = "a.txt") throws {
        let (message, failed) = chat.toolExecutor!.writeFile(["path": name, "content": content])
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
