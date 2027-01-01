import Foundation
import AcceptanceSupport
import BurinHostCoreBindings
import XCTest
@testable import BurinCore

final class SessionInputRuntimeIntegrationTests: XCTestCase {
    override func setUpWithError() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
    }

    @MainActor
    func testPrivateInputsReachTheNativeRuntimeBeforeTheFirstPrompt() async throws {
        _ = try SubprocessIntegrationTestSupport.requireResolved(
            HarnVMBridge.findBurinRuntimeBinary(), named: "burin-cli"
        )
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-inputs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sandbox = root.appendingPathComponent("sandbox.json")
        try "{}\n".write(to: sandbox, atomically: true, encoding: .utf8)
        let config = HarnVMConfig(
            timeoutSeconds: 60,
            extraEnvironment: ["HARN_SECRET_PROVIDERS": "env", "BURIN_SKIP_KEYCHAIN": "1", "BURIN_SANDBOX_CONFIG": sandbox.path],
            sessionEnvironmentPolicy: .isolated
        )
        let launcher = try XCTUnwrap(HarnVMBridge.findRuntimeLauncher(config: config))
        XCTAssertEqual(launcher.kind, .burin)
        let pipeline = root.appendingPathComponent("inputs.harn")
        try """
        fn main(harness: Harness) {
          const inputs = harness.secrets.inputs()
          assert_eq(inputs.len(), 2)
          const secret = inputs.filter({ input -> input.name == "SERVICE_KEY" }).to_list()[0]
          const variable = inputs.filter({ input -> input.name == "REGION" }).to_list()[0]
          assert(secret.value == nil, "Secret values must not be readable")
          assert_eq(variable.value, "west")
          assert(harness.secrets.remove_input("SERVICE_KEY"), "The private grant must exist")
          assert_eq(harness.secrets.inputs().len(), 1)
          harness.stdio.println("PRIVATE_INPUT_TRANSFER_REACHED")
        }
        """.write(to: pipeline, atomically: true, encoding: .utf8)
        let inputs = HostSessionInputs(mayOpenSavedCredentials: false)
        for (name, kind, value) in [
            ("SERVICE_KEY", InputKind.secret, "native-transfer-value-canary"),
            ("REGION", InputKind.variable, "west")
        ] {
            let spec = try inputs.draft(name: name, kind: kind, retention: .session, websites: [], nowMs: 0)
            _ = try inputs.put(spec: spec, value: value, replace: false, nowMs: 0)
        }
        let owner = HarnWorkspaceRuntime()
        let lease = try await owner.acquire(
            launcher: launcher, config: config, pipelinePath: pipeline.path,
            projectRoot: root.path, mode: nil
        )
        defer { owner.release(lease); owner.retire() }
        let turn = lease.turn
        let output = MutexBox(initialState: "")
        turn.bridge.onNotification = { _, params in
            if let text = params?["update"]?["content"]?["text"]?.stringValue {
                output.withLock { $0 += text }
            }
        }
        let receipt = try await turn.run(.init(
            pipelinePath: pipeline.path, task: "Check private input transfer", projectRoot: root.path,
            sessionInputs: inputs
        ))
        XCTAssertEqual(receipt.promptStopReason, "end_turn")
        XCTAssertTrue(output.withLock { $0.contains("PRIVATE_INPUT_TRANSFER_REACHED") },
                      "The actual runtime must consume the transfer before running the prompt")
        XCTAssertFalse(output.withLock { $0.contains("native-transfer-value-canary") })
    }
}
