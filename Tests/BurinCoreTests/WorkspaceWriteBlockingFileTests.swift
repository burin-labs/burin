import XCTest
@testable import BurinCore

/// A file that sits where a mutation needs a directory is refused, never
/// removed. Drives the `workspace.*` host
/// capabilities the agent's write, move, and create-directory tools call,
/// both with the IDE tool executor and through the executor-less fallback.
final class WorkspaceWriteBlockingFileTests: XCTestCase {
    private let readme = "# Project\n\nUser content that must survive.\n"

    private func makeProject() throws -> String {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("write-blocking-\(UUID().uuidString)")
            .path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: root) }
        try readme.write(toFile: root + "/README.md", atomically: true, encoding: .utf8)
        return root
    }

    private func makeServer(projectRoot: String, withExecutor: Bool) -> HarnHostServer {
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        if withExecutor {
            env.toolExecutor = CoreToolExecutor(projectRoot: projectRoot)
        }
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        return HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)
    }

    private func call(
        _ server: HarnHostServer,
        _ operation: String,
        _ params: [String: Any]
    ) async throws -> [String: Any] {
        let result = try await server.dispatchHostCall(
            capability: "workspace",
            operation: operation,
            params: params
        )
        return try XCTUnwrap(result as? [String: Any], "workspace.\(operation) result")
    }

    private func assertReadmeIntact(_ root: String, file: StaticString = #filePath, line: UInt = #line) {
        var isDirectory: ObjCBool = true
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: root + "/README.md", isDirectory: &isDirectory),
            "README.md was removed", file: file, line: line
        )
        XCTAssertFalse(isDirectory.boolValue, "README.md was replaced by a directory", file: file, line: line)
        XCTAssertEqual(
            try? String(contentsOfFile: root + "/README.md", encoding: .utf8), readme,
            file: file, line: line
        )
    }

    func testWriteUnderAFileIsRefusedAndKeepsTheFile() async throws {
        for withExecutor in [true, false] {
            let root = try makeProject()
            let server = makeServer(projectRoot: root, withExecutor: withExecutor)

            let result = try await call(server, "write_text", ["path": "README.md/x", "content": "new"])

            XCTAssertEqual(result["success"] as? Bool, false, "executor=\(withExecutor)")
            XCTAssertEqual(
                result["message"] as? String,
                "Cannot write README.md/x: README.md is a file, not a directory. Nothing was changed.",
                "executor=\(withExecutor)"
            )
            assertReadmeIntact(root)
        }
    }

    func testDeeperBlockingAncestorIsRefusedAndKeepsTheFile() async throws {
        let root = try makeProject()
        let server = makeServer(projectRoot: root, withExecutor: true)

        let result = try await call(server, "write_text", ["path": "README.md/a/b/c.txt", "content": "new"])

        XCTAssertEqual(result["success"] as? Bool, false)
        XCTAssertEqual(
            result["message"] as? String,
            "Cannot write README.md/a/b/c.txt: README.md is a file, not a directory. Nothing was changed."
        )
        assertReadmeIntact(root)
    }

    func testSymlinkToAFileBlocksLikeTheFile() async throws {
        let root = try makeProject()
        try FileManager.default.createSymbolicLink(atPath: root + "/docs", withDestinationPath: root + "/README.md")
        let server = makeServer(projectRoot: root, withExecutor: true)

        let result = try await call(server, "write_text", ["path": "docs/x.md", "content": "new"])

        XCTAssertEqual(result["success"] as? Bool, false)
        XCTAssertEqual(
            result["message"] as? String,
            "Cannot write docs/x.md: docs is a file, not a directory. Nothing was changed."
        )
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: root + "/docs"),
            root + "/README.md"
        )
        assertReadmeIntact(root)
    }

    func testMoveAndCreateDirectoryUnderAFileAreRefused() async throws {
        for withExecutor in [true, false] {
            let root = try makeProject()
            try "moved".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)
            let server = makeServer(projectRoot: root, withExecutor: withExecutor)

            let move = try await call(server, "move", ["path": "a.txt", "new_path": "README.md/a.txt"])
            XCTAssertEqual(move["success"] as? Bool, false, "executor=\(withExecutor)")
            XCTAssertEqual(
                move["message"] as? String,
                "Cannot move a.txt to README.md/a.txt: README.md is a file, not a directory. Nothing was changed."
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/a.txt"))

            let mkdir = try await call(server, "create_directory", ["path": "README.md/sub"])
            XCTAssertEqual(mkdir["success"] as? Bool, false, "executor=\(withExecutor)")
            XCTAssertEqual(
                mkdir["message"] as? String,
                "Cannot create directory README.md/sub: README.md is a file, not a directory. Nothing was changed."
            )
            assertReadmeIntact(root)
        }
    }

    /// Negative control: a nested write into missing directories still
    /// creates them, so the refusal is specific to a blocking file.
    func testNestedWriteStillCreatesMissingDirectories() async throws {
        for withExecutor in [true, false] {
            let root = try makeProject()
            let server = makeServer(projectRoot: root, withExecutor: withExecutor)

            let result = try await call(server, "write_text", ["path": "src/new/deep/x.txt", "content": "hello"])

            XCTAssertEqual(result["success"] as? Bool, true, "executor=\(withExecutor): \(result)")
            XCTAssertEqual(try String(contentsOfFile: root + "/src/new/deep/x.txt", encoding: .utf8), "hello")
            assertReadmeIntact(root)
        }
    }
}
