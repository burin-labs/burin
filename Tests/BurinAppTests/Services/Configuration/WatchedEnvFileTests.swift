import BurinCore
import XCTest
@testable import BurinApp

final class WatchedEnvFileTests: XCTestCase {
    /// Values come from memory, so each way a file can change has to be noticed.
    @MainActor
    func testEveryKindOfChangeIsReadAgain() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WatchedEnvFile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(".env")
        let env = WatchedEnvFile(paths: [file.path])
        XCTAssertEqual(env.values, [:])

        func expect(_ value: String?, after step: String, _ change: () throws -> Void) rethrows {
            let changed = expectation(forNotification: WatchedEnvFile.didChange, object: env)
            try change()
            wait(for: [changed], timeout: 10)
            XCTAssertEqual(env.values["MODEL"], value, step)
        }
        try expect("one", after: "creating it") { try "MODEL=one\n".write(to: file, atomically: false, encoding: .utf8) }
        try expect("three", after: "editing it in place") {
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: Data("MODEL=three\n".utf8))
            try handle.close()
        }
        try expect("four", after: "replacing it") { try "MODEL=four\n".write(to: file, atomically: true, encoding: .utf8) }
        try expect(nil, after: "deleting it") { try FileManager.default.removeItem(at: file) }

        // Launched from Finder the watched folder is "/": other files must not count as a change.
        let quiet = expectation(forNotification: WatchedEnvFile.didChange, object: env)
        quiet.isInverted = true
        for i in 0..<50 { try "x".write(to: folder.appendingPathComponent("\(i)"), atomically: true, encoding: .utf8) }
        wait(for: [quiet], timeout: 0.5)
    }

    func testAFileThatStopsCountingGivesNothingAtOnce() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).env")
        try "MODEL=one\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let isTrusted = MutexBox(initialState: true)
        let env = WatchedEnvFile(paths: [file.path], counting: { _ in isTrusted.withLock { $0 } })
        XCTAssertEqual(env.values["MODEL"], "one")
        isTrusted.withLock { $0 = false }
        XCTAssertNil(env.values["MODEL"])
    }
}
