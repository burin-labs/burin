import XCTest
@testable import BurinCore

final class HarnBundledSessionEnvironmentTests: XCTestCase {
    func testBundledLaunchAdmitsItsStagedPipelineRoot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-staged-grant-\(UUID().uuidString)", isDirectory: true)
        let script = directory.appendingPathComponent("fake-harn.py")
        let log = directory.appendingPathComponent("stdin.jsonl")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try fakeHarnScript().write(to: script, atomically: true, encoding: .utf8)
        let environment = ["BURIN_FAKE_HARN_LOG": log.path]
        let pipeline = try XCTUnwrap(HarnVMBridge.resolvePipeline(named: "mode/auto", projectRoot: directory.path))
        let vm = makeHarnTestBridge(
            binaryPath: "/usr/bin/python3",
            config: HarnVMConfig(
                timeoutSeconds: 30,
                launchArgumentsPrefix: [script.path],
                extraEnvironment: environment,
                sessionEnvironmentPolicy: .granting(environmentVariables: environment.keys)
            )
        )
        defer { vm.cancel() }
        try await vm.start(pipelinePath: pipeline, task: "test", projectRoot: directory.path)
        let request = try XCTUnwrap(readJSONRPCRequest(in: log, method: "session/new"))
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        let policy = try XCTUnwrap(params["environmentPolicy"] as? [String: Any])
        let grants = try XCTUnwrap(policy["grants"] as? [[String: Any]])
        let root = try XCTUnwrap(grants.first { ($0["expose_as_env"] as? String) == "BURIN_PIPELINE_DIR" })
        XCTAssertEqual(root["expose_to"] as? String, "in_process")
        XCTAssertFalse(grants.contains { ($0["expose_as_env"] as? String) == "BURIN_PIPELINE" })
        vm.cancel()
        _ = await vm.waitForExit()
    }
}
