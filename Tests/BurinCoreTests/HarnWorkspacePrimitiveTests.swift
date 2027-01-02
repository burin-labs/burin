@testable import BurinCore
import XCTest

final class HarnWorkspacePrimitiveTests: XCTestCase {
    private var tempDir: String!

    override func setUp() {
        super.setUp()
        tempDir = NSTemporaryDirectory() + "harn-workspace-primitives-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    private func makeServer(tools: CoreToolExecutor? = nil) -> HarnHostServer {
        let environment = MinimalAgentEnvironment(projectRoot: tempDir)
        environment.toolExecutor = tools
        let delegate = MinimalAgentDelegate()
        let config = AgentPipelineConfig(selectedModelId: "stub-model", selectedProvider: "stub")
        let context = AgentContext(projectRoot: tempDir, task: "primitive-test", config: config)
        let bridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        return HarnHostServer(context: context, environment: environment, delegate: delegate, pipelineBridge: bridge)
    }

    private func makeOutsideFixture(_ name: String, _ content: String) throws -> String {
        let outsideRoot = tempDir + "-outside"
        try FileManager.default.createDirectory(atPath: outsideRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: outsideRoot) }
        let path = (outsideRoot as NSString).appendingPathComponent(name)
        try content.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func hostCall(
        _ server: HarnHostServer,
        _ name: String,
        _ args: [String: ACPValue]
    ) async throws -> ACPValue {
        let request = ACPRequest(id: 1, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([.string(name), .object(args)])
        ]))
        return try await server.handleRequest(request)
    }

    private func readFile(_ path: String) async throws -> ACPValue {
        let request = ACPRequest(id: 1, method: "fs/read_text_file", params: .object(["path": .string(path)]))
        return try await makeServer().handleRequest(request)
    }

    @MainActor
    func testStepUndoUsesTheHostCallIdentityAndLeavesLaterWritesAlone() async throws {
        let tools = CoreToolExecutor(projectRoot: tempDir)
        let server = makeServer(tools: tools)
        for (id, path, text) in [("first", "a", "one"), ("first", "b", "two"), ("second", "a", "three")] {
            let request = ACPRequest(id: 1, method: "host/call", params: .object([
                "name": .string("workspace.write_text"),
                "args": .object(["path": .string(path), "content": .string(text)]),
                "_meta": .object(["harn": .object(["toolCallId": .string(id)])])
            ]))
            let result = try await server.handleRequest(request)
            XCTAssertEqual(result["success"]?.boolValue, true)
        }
        XCTAssertTrue(tools.hasChanges(forStep: "first"))
        XCTAssertFalse(tools.hasChanges(forStep: "other"))
        var visited: [String] = []
        tools.undoChanges(forStep: "first") { file in
            visited.append(file.path)
            XCTAssertEqual(file.hasOtherChanges, file.path == "a")
            return !file.hasOtherChanges
        }
        XCTAssertEqual(visited, ["a", "b"])
        XCTAssertEqual(tools.takeChanges().changes.map(\.path), ["a", "a"])
        XCTAssertFalse(tools.hasChanges(forStep: "first"))
    }

    func testReadFileRejectsOutsideWorkspacePath() async throws {
        let outsidePath = try makeOutsideFixture("secrets.txt", "outside-secret\n")

        let result = try await readFile(outsidePath)

        XCTAssertNil(result["content"]?.stringValue, "should not read an absolute path outside the workspace")
        XCTAssertEqual(result["is_error"]?.boolValue, true)
    }

    func testReadFileRejectsSymlinkEscape() async throws {
        let outsidePath = try makeOutsideFixture("secrets.txt", "outside-secret\n")
        let linkPath = (tempDir as NSString).appendingPathComponent("secrets.txt")
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: outsidePath)

        let result = try await readFile("secrets.txt")

        XCTAssertNil(result["content"]?.stringValue, "should not read through a symlink escape")
        XCTAssertEqual(result["is_error"]?.boolValue, true)
    }

    func testNullsSurviveTheConversionToFoundationJSON() throws {
        let value = ACPValue.object(["nulls": .array([.null, .object(["value": .null])])])
        let record = try XCTUnwrap(value.jsonObject as? [String: Any])
        let nulls = try XCTUnwrap(record["nulls"] as? [Any])
        XCTAssertTrue(nulls[0] is NSNull)
        XCTAssertTrue((nulls[1] as? [String: Any])?["value"] is NSNull)
    }

    /// What a reply asked for before it was stopped, and what comes only after that.
    func testAStoppedReplyStartsNoProgram() async {
        let folder: String = tempDir
        for wanted in [true, false] {
            let mark = "\(folder)/started-\(wanted)"
            let isWanted: @Sendable () -> Bool = { wanted }
            let started = await HostRequest.$isWanted.withValue(isWanted) {
                await PRMonitorHostShell.run(executable: "touch", arguments: [mark], currentDirectory: folder)
            }
            XCTAssertEqual(started.exitCode == 0, wanted, started.output)
            XCTAssertEqual(FileManager.default.fileExists(atPath: mark), wanted)
        }
    }

    /// Features without a `CoreToolExecutor`, as an edit in a single file, change files this way.
    func testAStoppedRunChangesNoFileWithoutAnExecutorEither() async throws {
        let server = makeServer()
        let folder = URL(fileURLWithPath: tempDir)
        let old = CoreToolExecutor.contentHashLabel(Data("text".utf8))
        let calls: [(String, [String: ACPValue])] = [
            ("workspace.write_text", ["path": .string("sub/new.txt"), "content": .string("text")]),
            ("workspace.compare_swap_text", [
                "path": .string("old.txt"), "content": .string("changed"), "expected_hash": .string(old)
            ]),
            ("workspace.move", ["path": .string("old.txt"), "new_path": .string("sub/old.txt")]),
            ("workspace.create_directory", ["path": .string("sub")]),
            ("workspace.delete", ["path": .string("old.txt")])
        ]
        for (name, args) in calls {
            for wanted in [false, true] {
                for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                    try FileManager.default.removeItem(at: file)
                }
                try "text".write(to: folder.appendingPathComponent("old.txt"), atomically: true, encoding: .utf8)
                let isWanted: @Sendable () -> Bool = { wanted }
                let answer = try await HostRequest.$isWanted.withValue(isWanted) { try await hostCall(server, name, args) }
                XCTAssertEqual(answer["success"]?.boolValue, wanted, "\(name): \(answer)")
                let files = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
                let text = try? String(contentsOf: folder.appendingPathComponent("old.txt"), encoding: .utf8)
                XCTAssertEqual(files == ["old.txt"] && text == "text", !wanted, "\(name) \(wanted): \(files)")
            }
        }
    }

    func testValidateStructuredAcceptsJSON() async throws {
        let result = try await hostCall(makeServer(), "workspace.validate_structured", [
            "content": .string("{\"a\": 1, \"b\": [1,2,3]}"),
            "kind": .string("json")
        ])
        XCTAssertEqual(result["valid"]?.boolValue, true)
    }

    func testValidateStructuredRejectsBadJSON() async throws {
        let result = try await hostCall(makeServer(), "workspace.validate_structured", [
            "content": .string("{not valid"),
            "kind": .string("json")
        ])
        XCTAssertEqual(result["valid"]?.boolValue, false)
        XCTAssertNotNil(result["message"]?.stringValue)
    }

    func testValidateStructuredRejectsYAMLTabs() async throws {
        let result = try await hostCall(makeServer(), "workspace.validate_structured", [
            "content": .string("key:\n\tvalue: 1\n"),
            "kind": .string("yaml")
        ])
        XCTAssertEqual(result["valid"]?.boolValue, false)
    }
}
