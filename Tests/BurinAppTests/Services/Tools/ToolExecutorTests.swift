import XCTest
@testable import BurinApp
@testable import BurinCore

/// Workspace methods used by host capabilities.
final class ToolExecutorTests: XCTestCase {
    var executor: ToolExecutor!
    var tempDir: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "burin-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        executor = ToolExecutor(projectRoot: tempDir)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    // MARK: - Native workspace effects used by HarnHostServer

    func testWriteFileMethodWritesAndTracksChange() {
        let (message, isError) = executor.writeFile([
            "path": "test.txt",
            "content": "Hello, Burin!"
        ])
        XCTAssertFalse(isError, "writeFile should succeed: \(message)")
        XCTAssertTrue(message.contains("Wrote"))
        let filePath = (tempDir as NSString).appendingPathComponent("test.txt")
        XCTAssertEqual(try String(contentsOfFile: filePath, encoding: .utf8), "Hello, Burin!")
        XCTAssertEqual(executor.changedFiles.count, 1)
    }

    func testWriteFileMethodCreatesIntermediateDirectories() {
        let (_, isError) = executor.writeFile([
            "path": "deep/nested/dir/file.txt",
            "content": "nested content"
        ])
        XCTAssertFalse(isError)
        let filePath = (tempDir as NSString).appendingPathComponent("deep/nested/dir/file.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: filePath))
    }

    func testCreateDirectoryMethod() {
        let (_, isError) = executor.createDirectory(["path": "src/routes"])
        XCTAssertFalse(isError)
        let dirPath = (tempDir as NSString).appendingPathComponent("src/routes")
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirPath, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
    }

    func testMoveFileMethod() throws {
        let source = (tempDir as NSString).appendingPathComponent("source.txt")
        try "content".write(toFile: source, atomically: true, encoding: .utf8)
        let (_, isError) = executor.moveFile([
            "path": "source.txt",
            "new_path": "moved.txt"
        ])
        XCTAssertFalse(isError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: (tempDir as NSString).appendingPathComponent("moved.txt")
            )
        )
    }
}
