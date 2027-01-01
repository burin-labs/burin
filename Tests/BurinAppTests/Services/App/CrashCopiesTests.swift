import XCTest
@testable import BurinApp

@MainActor
final class CrashCopiesTests: XCTestCase {
    private var base: URL!
    private var one: String!
    private var two: String!
    private var mayWrite = true
    private var copies: CrashCopies!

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

    func testEachProjectKeepsItsOwnCopies() throws {
        let first = document("a.txt", in: one, typed: "typed in one"), second = document("a.txt", in: two, typed: "typed in two")
        copies.update([first, second])
        XCTAssertEqual(texts(in: one), ["typed in one"])
        XCTAssertEqual(texts(in: two), ["typed in two"])
        // Work in the second project does not freeze the first one's copy.
        first.change(to: "typed more", basedOn: first.content)
        copies.update([first, second])
        XCTAssertEqual(texts(in: one), ["typed more"])
        copies.update([second])
        XCTAssertEqual(texts(in: one), [])
        XCTAssertEqual(texts(in: two), ["typed in two"])
    }

    func testCopiesOfAnEarlierRunWaitForThePerson() throws {
        copies.update([document("a.txt", in: one, typed: "before the crash")])
        let after = nextRun()
        after.update([])
        after.update([document("a.txt", in: one, typed: "after it")])
        after.update([])
        let left = after.left(in: one)
        XCTAssertEqual(left.map(\.cachedContent), ["before the crash"])
        after.remove(left)
        XCTAssertEqual(texts(in: one), [])
    }

    func testAnUntitledFileIsKept() throws {
        let draft = document("Untitled", in: one, typed: "only here")
        draft.markAsUnsavedDraft()
        let empty = document("Untitled-1", in: one, typed: "")
        empty.markAsUnsavedDraft()
        copies.update([draft, empty])
        let left = nextRun().left(in: one)
        XCTAssertEqual(left.map(\.cachedContent), ["only here"])
        XCTAssertEqual(left.map(\.isDraft), [true])
    }

    func testDifferentEditsToOneFileAreBothKept() throws {
        let edits = ["in one window", "in another", "in another"].map { document("a.txt", in: one, typed: $0) }
        copies.update(edits)
        XCTAssertEqual(texts(in: one), ["in another", "in one window"])
    }

    func testAPathLongerThanAFileNameIsKept() throws {
        let folder = (0..<30).map { "folder-number-\($0)" }.joined(separator: "/")
        copies.update([document("\(folder)/b.txt", in: one, typed: "deep")])
        XCTAssertEqual(texts(in: one), ["deep"])
    }

    func testAProjectThatCannotBeWrittenToIsLeftAlone() throws {
        mayWrite = false
        copies.update([document("a.txt", in: one, typed: "typed")])
        XCTAssertFalse(FileManager.default.fileExists(atPath: one + "/.burin"))
        XCTAssertEqual(texts(in: one), ["typed"])
        XCTAssertEqual(texts(in: two), [])
    }

    func testACopyThatCannotBeReplacedStays() throws {
        let document = document("a.txt", in: one, typed: "typed")
        copies.update([document])
        let folder = one + "/.burin/unsaved"
        try Data().write(to: base.appendingPathComponent("recovery"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        document.change(to: "typed more", basedOn: document.content)
        copies.update([document])
        XCTAssertEqual(texts(in: one), ["typed"])
    }

    func testSavedTextIsNotOffered() throws {
        copies.update([document("a.txt", in: one, typed: "typed")])
        try "typed".write(toFile: one + "/a.txt", atomically: true, encoding: .utf8)
        XCTAssertEqual(texts(in: one), [])
    }

    /// What a later run of Burin would offer.
    private func texts(in project: String) -> [String] { nextRun().left(in: project).map(\.cachedContent).sorted() }

    private func nextRun() -> CrashCopies {
        CrashCopies(burinFolder: base.appendingPathComponent("recovery"), mayWrite: { [unowned self] _ in mayWrite })
    }

    private func document(_ name: String, in project: String, typed: String) -> DocumentModel {
        let document = DocumentModel(filePath: project + "/" + name)
        document.project = project
        document.change(to: typed, basedOn: document.content)
        return document
    }
}
