import XCTest
@testable import BurinApp

@MainActor
final class CrashCopiesTests: XCTestCase {
    private var base: URL!
    private var one: String!
    private var two: String!
    private var copies: CrashCopies!

    private var folder: URL { base.appendingPathComponent("burin/recovery/unsaved") }

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("copies-\(UUID().uuidString)")
        for name in ["one", "two"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true)
            try "saved\n".write(to: base.appendingPathComponent("\(name)/a.txt"), atomically: true, encoding: .utf8)
        }
        one = base.appendingPathComponent("one").path
        two = base.appendingPathComponent("two").path
        copies = nextRun()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: base) }

    func testEachProjectGetsItsOwnCopies() async throws {
        let first = document("a.txt", in: one, typed: "typed in one"), second = document("a.txt", in: two, typed: "typed in two")
        copies.update([first, second])
        await assertLeft(["typed in one"], in: one)
        await assertLeft(["typed in two"], in: two)
        first.change(to: "typed more", basedOn: first.content)
        copies.update([first, second])
        await assertLeft(["typed more"], in: one)
        copies.update([second])
        await assertLeft([], in: one)
        await assertLeft(["typed in two"], in: two)
    }

    func testAFileOpenInTwoProjectsIsOfferedInBoth() async throws {
        let document = document("a.txt", in: one, typed: "typed")
        copies.update([document])
        await assertLeft([], in: two)
        // The text is the same, but the copy has to say so.
        document.projects.insert(two)
        copies.update([document])
        await assertLeft(["typed"], in: one)
        await assertLeft(["typed"], in: two)
    }

    /// A folder from elsewhere must not say what Burin restores, or to which file.
    func testCopiesInsideAProjectAreNotRead() async throws {
        copies.update([document("a.txt", in: one, typed: "typed")])
        copies.finish()
        let planted = URL(fileURLWithPath: two).appendingPathComponent(".burin/unsaved/planted.burin-unsaved")
        try FileManager.default.createDirectory(at: planted.deletingLastPathComponent(), withIntermediateDirectories: true)
        let real = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        // With `two` as its project it would be offered, were it read.
        let text = try String(contentsOf: real, encoding: .utf8).replacingOccurrences(of: "\\/one", with: "\\/two")
        try text.write(to: planted, atomically: true, encoding: .utf8)
        await assertLeft([], in: two)
        XCTAssertTrue(FileManager.default.fileExists(atPath: planted.path))
        // The same copy in Burin's own folder is offered.
        try text.write(to: folder.appendingPathComponent("moved.burin-unsaved"), atomically: true, encoding: .utf8)
        await assertLeft(["typed"], in: two)
    }

    func testNothingIsWrittenToTheProjectAndNobodyElseMayReadACopy() async throws {
        copies.update([document("a.txt", in: one, typed: "typed")])
        copies.finish()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: one), ["a.txt"])
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(try permissions(folder.path), 0o700)
        XCTAssertEqual(try permissions(folder.appendingPathComponent(files[0]).path), 0o600)
    }

    func testAProjectOpenedThroughALinkFindsItsCopies() async throws {
        let link = base.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: one)
        copies.update([document("a.txt", in: link, typed: "typed")])
        await assertLeft(["typed"], in: one)
        await assertLeft(["typed"], in: link)
    }

    func testCopiesOfAnEarlierRunWaitForThePerson() async throws {
        copies.update([document("a.txt", in: one, typed: "before the crash")])
        copies.finish()
        let after = nextRun()
        after.update([])
        after.update([document("a.txt", in: one, typed: "after it")])
        after.update([])
        let left = await after.left(in: one)
        XCTAssertEqual(left.map(\.cachedContent), ["before the crash"])
        after.discard(left)
        after.finish()
        await assertLeft([], in: one)
    }

    func testARestoredCopyGoesOnlyOnceItsTextIsOnDiskAgain() async throws {
        copies.update([document("a.txt", in: one, typed: "before the crash")])
        copies.finish()
        let after = nextRun()
        let left = await after.left(in: one)
        // As when the new copy could not be written.
        after.update([])
        after.restored(left, of: left)
        after.finish()
        await assertLeft(["before the crash"], in: one)

        after.update([document("a.txt", in: one, typed: "before the crash")])
        after.restored(left, of: left)
        after.finish()
        XCTAssertFalse(FileManager.default.fileExists(atPath: left[0].copy.path))
        await assertLeft(["before the crash"], in: one)
    }

    /// Two windows on a project ask about the same copies.
    func testAnAnswerCountsForEveryWindow() async throws {
        copies.update([document("a.txt", in: one, typed: "a"), document("b.txt", in: one, typed: "b")])
        copies.finish()
        let after = nextRun()
        let left = await after.left(in: one)
        XCTAssertEqual(left.count, 2)
        var answers: [Set<URL>] = []
        let listener = after.answered.sink { answers.append($0) }
        after.restored([left[0]], of: left)
        after.discard(left)
        XCTAssertEqual(answers, [Set(left.map(\.copy)), Set(left.map(\.copy))])
        listener.cancel()
    }

    func testAnUntitledFileIsKept() async throws {
        let draft = document("Untitled", in: one, typed: "only here")
        draft.markAsUnsavedDraft()
        let empty = document("Untitled-1", in: one, typed: "")
        empty.markAsUnsavedDraft()
        copies.update([draft, empty])
        copies.finish()
        let left = await nextRun().left(in: one)
        XCTAssertEqual(left.map(\.cachedContent), ["only here"])
        XCTAssertEqual(left.map(\.isDraft), [true])
    }

    func testAnUntitledFileTakesANewNameWhenItsOwnIsInUse() async throws {
        let draft = document("Untitled.py", in: one, typed: "only here")
        draft.markAsUnsavedDraft()
        copies.update([draft])
        copies.finish()
        func left() async throws -> RecoverableFile {
            let left = await nextRun().left(in: one)
            return try XCTUnwrap(left.first)
        }
        let file = try await left()
        XCTAssertEqual(file.destination(openDocuments: [:]), draft.filePath)
        XCTAssertNil(file.warning(openDocuments: [:]))

        let empty = document("Untitled.py", in: one, typed: ""), other = document("Untitled.py", in: one, typed: "something else")
        XCTAssertEqual(file.destination(openDocuments: [draft.filePath: empty]), draft.filePath)
        XCTAssertEqual(file.destination(openDocuments: [draft.filePath: other]), one + "/Untitled-1.py")
        XCTAssertNotNil(file.warning(openDocuments: [draft.filePath: other]))

        try "a real file".write(toFile: draft.filePath, atomically: true, encoding: .utf8)
        let later = try await left()
        XCTAssertEqual(later.destination(openDocuments: [:]), one + "/Untitled-1.py")
    }

    func testTheRowSaysWhenRestoringReplacesNewerText() async throws {
        let edited = document("a.txt", in: one, typed: "typed")
        copies.update([edited])
        copies.finish()
        var left = await nextRun().left(in: one)
        XCTAssertEqual(left.map(\.changedOnDisk), [false])
        XCTAssertNil(left[0].warning(openDocuments: [:]))
        XCTAssertNil(left[0].warning(openDocuments: [edited.filePath: edited]), "the same text is no loss")
        let other = document("a.txt", in: one, typed: "typed elsewhere")
        XCTAssertNotNil(left[0].warning(openDocuments: [edited.filePath: other]))

        try "changed since\n".write(toFile: one + "/a.txt", atomically: true, encoding: .utf8)
        left = await nextRun().left(in: one)
        XCTAssertEqual(left.map(\.changedOnDisk), [true])
        XCTAssertNotNil(left[0].warning(openDocuments: [:]))
    }

    func testDifferentEditsToOneFileAreBothKept() async throws {
        copies.update(["in one window", "in another", "in another"].map { document("a.txt", in: one, typed: $0) })
        await assertLeft(["in another", "in one window"], in: one)
        // Restoring both at once would leave only the last.
        let left = await nextRun().left(in: one)
        XCTAssertEqual(RecoveryPromptView.initialSelection(of: left).count, 1)
    }

    func testAPathLongerThanAFileNameIsKept() async throws {
        let folder = (0..<30).map { "folder-number-\($0)" }.joined(separator: "/")
        copies.update([document("\(folder)/b.txt", in: one, typed: "deep")])
        await assertLeft(["deep"], in: one)
    }

    func testACopyThatCannotBeReplacedStays() async throws {
        let document = document("a.txt", in: one, typed: "typed")
        copies.update([document])
        copies.finish()
        // Something else is where the next copy is first written.
        let name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path).first)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(name + ".new/full"), withIntermediateDirectories: true)
        document.change(to: "typed more", basedOn: document.content)
        copies.update([document])
        await assertLeft(["typed"], in: one)
    }

    func testSavedTextIsNotOffered() async throws {
        copies.update([document("a.txt", in: one, typed: "typed")])
        copies.finish()
        try "typed".write(toFile: one + "/a.txt", atomically: true, encoding: .utf8)
        await assertLeft([], in: one)
    }

    /// What a later run of Burin would offer.
    private func assertLeft(_ texts: [String], in project: String, line: UInt = #line) async {
        copies.finish()
        let left = await nextRun().left(in: project)
        XCTAssertEqual(left.map(\.cachedContent).sorted(), texts, line: line)
    }

    private func nextRun() -> CrashCopies { CrashCopies(folder: folder) }

    private func permissions(_ path: String) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
    }

    private func document(_ name: String, in project: String, typed: String) -> DocumentModel {
        let document = DocumentModel(filePath: project + "/" + name)
        document.projects = [project]
        document.change(to: typed, basedOn: document.content)
        return document
    }
}
