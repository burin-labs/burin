import XCTest
@testable import BurinCore

final class HarnVMBridgePrelaunchShutdownTests: XCTestCase {
    func testBothRuntimeRoutesBindLaunchAndSessionToTheSelectedWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-binding-\(UUID())")
        for name in ["staged", "selected-workspace", "unselected-workspace"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        for kind in [HarnRuntimeLauncher.Kind.harn, .burin] {
            let log = root.appendingPathComponent("\(kind.rawValue)-requests.jsonl")
            let capture = root.appendingPathComponent("\(kind.rawValue)-launch.json")
            let script = root.appendingPathComponent("\(kind.rawValue).py")
            try """
            import json, os, sys
            with open(os.environ["BURIN_FAKE_HARN_LAUNCH"], "w") as capture:
                json.dump({"argv": sys.argv[1:], "projectRoot": os.environ.get("HARN_PROJECT_ROOT")}, capture)
            \(fakeHarnScript())
            """.write(to: script, atomically: true, encoding: .utf8)
            let selected = root.appendingPathComponent("selected-workspace").path
            let bridge = HarnAgentTurn(
                launcher: HarnRuntimeLauncher(kind: kind, binaryPath: "/usr/bin/python3"),
                config: HarnVMConfig(
                    timeoutSeconds: 10, launchArgumentsPrefix: [script.path],
                    extraEnvironment: [
                        "HARN_PROJECT_ROOT": selected,
                        "BURIN_FAKE_HARN_LOG": log.path,
                        "BURIN_FAKE_HARN_LAUNCH": capture.path
                    ], sessionEnvironmentPolicy: .isolated
                )
            ).bridge
            addTeardownBlock {
                bridge.close()
                _ = await bridge.waitForExit(timeout: 5)
            }
            try await bridge.start(
                pipelinePath: root.appendingPathComponent("staged/auto.harn").path,
                task: "root binding", projectRoot: root.appendingPathComponent("unselected-workspace").path
            )
            bridge.close()
            _ = await bridge.waitForExit(timeout: 5)
            let launched = try JSONDecoder().decode(ACPValue.self, from: Data(contentsOf: capture))
            XCTAssertEqual(launched["projectRoot"]?.stringValue, selected)
            let args = try XCTUnwrap(launched["argv"]?.arrayValue?.compactMap(\.stringValue))
            XCTAssertEqual(args.contains("--confine-workspace"), kind == .harn)
            if kind == .harn { XCTAssertTrue(args.contains(selected)) }
            let requests = try readFakeHarnLog(in: log)
            let session = try XCTUnwrap(requests.first { $0["method"] as? String == "session/new" })
            let params = try XCTUnwrap(session["params"] as? [String: Any])
            XCTAssertEqual(params["cwd"] as? String, selected)
            XCTAssertTrue(requests.contains { $0["method"] as? String == "session/prompt" })
        }
    }

    func testAnAgentWithoutAWorkspaceCannotLaunchUnderThePipelineDirectory() async throws {
        let bridge = makeHarnTestBridge(binaryPath: "/usr/bin/true", config: HarnVMConfig())
        do {
            try await bridge.start(pipelinePath: "/stage/pipelines/auto.harn", task: "test", projectRoot: " \n")
            XCTFail("An absent workspace must not fall back to the staged pipeline's directory")
        } catch HarnVMError.workspaceRootRequired {
            XCTAssertFalse(bridge.isRunning)
            let status = await bridge.waitForExit()
            XCTAssertEqual(status, -1)
        }
    }

    func testBothWaitMethodsReportNoChildBeforeLaunch() async {
        let bridge = makeHarnTestBridge(binaryPath: "/usr/bin/true", config: HarnVMConfig())
        bridge.cancel()
        let bounded = await bridge.waitForExit(timeout: 1)
        let unbounded = await bridge.waitForExit()
        XCTAssertEqual(bounded, -1)
        XCTAssertEqual(unbounded, -1)
    }
}
