import XCTest
@testable import BurinCore

/// The app and the terminal program keep their own copy of a project's metadata and save to the same files.
/// Two managers stand for the two programs here.
final class MetadataSharedSaveTests: XCTestCase {
    private var root = ""

    override func setUpWithError() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shared-save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        root = folder.path
    }

    override func tearDown() {
        MetadataStorage.shared.invalidate(projectRoot: root)
        try? FileManager.default.removeItem(atPath: root)
    }

    private func program() -> MetadataManager {
        MetadataStorage.shared.invalidate(projectRoot: root)
        return MetadataManager(projectRoot: root)
    }

    private func fields(_ namespace: String, in directory: String = "src") -> [String: MetadataValue]? {
        program().get(directory: directory, namespace: namespace)
    }

    private func file(_ namespace: String) -> URL {
        URL(fileURLWithPath: root).appendingPathComponent(".harn/metadata/\(namespace)/entries.json")
    }

    private func lock(_ namespace: String) -> FileTransaction {
        FileTransaction(resourceURL: file(namespace), permissions: .inherited, waitMilliseconds: 1000)
    }

    func testTwoProgramsWithOlderCopiesKeepEachOthersFields() throws {
        let start = program()
        start.set(directory: "src", namespace: "facts", data: ["first": .string("start"), "second": .string("start")])
        try start.save()

        let app = program(), terminal = program()
        app.set(directory: "src", namespace: "facts", data: ["first": .string("app")])
        try app.save()
        terminal.set(directory: "src", namespace: "facts", data: ["second": .string("terminal"), "third": .string("new")])
        try terminal.save()
        XCTAssertEqual(fields("facts"), ["first": .string("app"), "second": .string("terminal"), "third": .string("new")])

        // What a program saved once is no longer its change, so a later save must not bring it back.
        app.set(directory: "src", namespace: "facts", data: ["fourth": .string("app")])
        try app.save()
        XCTAssertEqual(fields("facts")?["second"], .string("terminal"))
        XCTAssertEqual(fields("facts")?["fourth"], .string("app"))
    }

    func testARemovedFieldStaysRemovedAndItsNeighborsStay() throws {
        let start = program()
        start.set(directory: "src", namespace: "facts", data: ["old": .string("x"), "kept": .string("y")])
        try start.save()

        let app = program(), terminal = program()
        terminal.set(directory: "src", namespace: "facts", data: ["new": .string("z")])
        try terminal.save()
        app.set(directory: "src", namespace: "facts", data: ["old": .null])
        try app.save()
        XCTAssertEqual(fields("facts"), ["kept": .string("y"), "new": .string("z")])
    }

    func testASaveWaitsForAProgramThatLetsGoOfTheFile() throws {
        let app = program()
        app.set(directory: "src", namespace: "facts", data: ["writer": .string("app")])
        let held = expectation(description: "the other program holds the file"), letGo = DispatchSemaphore(value: 0)
        let other = lock("facts")
        Thread.detachNewThread {
            try? other.withLock {
                held.fulfill()
                letGo.wait()
            }
        }
        wait(for: [held], timeout: 10)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { letGo.signal() }
        try app.save()
        XCTAssertEqual(fields("facts"), ["writer": .string("app")])
    }

    func testASaveThatGivesUpSaysSoChangesNothingAndCanBeRepeated() throws {
        let start = program()
        start.set(directory: "src", namespace: "aaa", data: ["value": .string("before")])
        start.set(directory: "src", namespace: "zzz", data: ["value": .string("before")])
        try start.save()

        let app = program()
        app.set(directory: "src", namespace: "aaa", data: ["value": .string("after")])
        app.set(directory: "src", namespace: "zzz", data: ["value": .string("after")])
        try lock("zzz").withLock {
            XCTAssertThrowsError(try app.save(tryingFor: 0.1))
        }
        XCTAssertEqual(fields("aaa"), ["value": .string("before")], "one topic was saved without the other")
        XCTAssertEqual(fields("zzz"), ["value": .string("before")])
        let left = try FileManager.default.contentsOfDirectory(atPath: file("aaa").deletingLastPathComponent().path)
        XCTAssertEqual(left.filter { $0.contains(".tmp-") }, [])

        try app.save()
        XCTAssertEqual(fields("aaa"), ["value": .string("after")])
        XCTAssertEqual(fields("zzz"), ["value": .string("after")])
    }

    func testAMissingFileGetsOnlyWhatChangedSinceTheLastSave() throws {
        let app = program()
        app.set(directory: "src", namespace: "facts", data: ["first": .string("1")])
        app.set(directory: "src", namespace: "other", data: ["old": .string("text")])
        try app.save()
        try FileManager.default.removeItem(at: URL(fileURLWithPath: root).appendingPathComponent(".harn/metadata"))
        app.set(directory: "src", namespace: "facts", data: ["second": .string("2")])
        try app.save()
        XCTAssertEqual(fields("facts"), ["second": .string("2")])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("other").path))
    }
}
