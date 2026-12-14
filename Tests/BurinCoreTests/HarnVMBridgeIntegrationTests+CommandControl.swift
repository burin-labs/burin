import Foundation
import AcceptanceSupport
import XCTest
@testable import BurinCore

extension HarnVMBridgeIntegrationTests {
    func testNativeCancelReachesHarnsBackgroundCommandAndDrainsItsResult() async throws {
        #if os(Windows)
        throw XCTSkip("The blocking-child fixture requires a POSIX FIFO")
        #else
        let bin = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let project = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-command-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: project) }
        let fifo = project.appendingPathComponent("command-input")
        let mkfifo = try XCTUnwrap(ExecutableResolver.resolve("mkfifo"))
        let created = try runProcess(executableURL: URL(fileURLWithPath: mkfifo), arguments: [fifo.path], environment: [:])
        XCTAssertEqual(created.exitCode, 0, created.combinedOutput)
        let pipeline = project.appendingPathComponent("main.harn")
        let fifoLiteral = try SubprocessIntegrationTestSupport.harnStringLiteral(fifo.path)
        try """
        pipeline default(harness: Harness, task: unknown) {
          const command = harness.tools.run_command({argv: ["cat", \(fifoLiteral)], background: true})
          assert(command.status == "running")
          harness.fs.write_text("handle.json", json_stringify(command))
          harness.obs.log_warn("background-command-ready")
          const terminal = harness.tools.wait_command({handle_id: command.handle_id, timeout_ms: 20000})
          harness.fs.write_text("terminal.json", json_stringify(terminal))
        }
        """.write(to: pipeline, atomically: true, encoding: .utf8)
        let vm = makeHarnTestBridge(binaryPath: bin, config: HarnVMConfig(timeoutSeconds: 20))
        addTeardownBlock {
            vm.cancel()
            _ = await vm.waitForExit(timeout: 5)
        }
        let ready = expectation(description: "Harn spawned the actual background command")
        vm.onNotification = { method, params in
            if method == "session/update",
               params?["update"]?["_meta"]?["harn"]?["message"]?.stringValue == "background-command-ready" {
                ready.fulfill()
            }
        }
        let running = Task {
            try await vm.start(pipelinePath: pipeline.path, task: "run", projectRoot: project.path)
        }
        await fulfillment(of: [ready], timeout: 10)
        let command = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: project.appendingPathComponent("handle.json"))
        ) as? [String: Any])
        XCTAssertEqual(command["status"] as? String, "running")
        XCTAssertGreaterThan(try XCTUnwrap(command["pid"] as? Int), 0)
        let handle = try XCTUnwrap(command["handle_id"] as? String)
        let cancelled = try await vm.cancelToolCallResult(toolCallId: "completed-run-call", handleID: handle)
        guard cancelled == .cancelled else {
            return XCTFail("native command cancellation was not accepted: \(cancelled)")
        }
        try await running.value
        let terminal = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: project.appendingPathComponent("terminal.json"))
        ) as? [String: Any])
        XCTAssertEqual(terminal["handle_id"] as? String, handle)
        XCTAssertEqual(terminal["status"] as? String, "killed")
        #endif
    }
}
