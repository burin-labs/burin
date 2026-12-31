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
    }
}
