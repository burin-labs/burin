//
//  HarnHostlibCodeIndexTests.swift
//  BurinCoreTests
//
//  End-to-end stress coverage for the live workspace state that moved
//  from `BurinCodeIndex` (Swift actor) into `harn-hostlib` (Rust) in
//  #403. Spawns a real `harn serve acp` VM via `LightweightPipelineRunner`
//  so the hostlib builtins are wired up — the in-process Harn test
//  runner (`harn test`) does not load hostlib, so the equivalent
//  guardrail cannot live in `Resources/pipeline-tests/tests/`.
//

import AcceptanceSupport
@testable import BurinCore
import XCTest

final class HarnHostlibCodeIndexTests: XCTestCase {
    private var tempDir: String!

    override func setUp() {
        super.setUp()
        tempDir = NSTemporaryDirectory() + "harn-hostlib-code-index-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(
            atPath: (tempDir as NSString).appendingPathComponent("src"),
            withIntermediateDirectories: true
        )
        try? "export const value = 1\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("src/value.ts"),
            atomically: true,
            encoding: .utf8
        )
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    /// Drives a tiny Harn pipeline through `LightweightPipelineRunner`
    /// (which runs the bundled Harn binary in `serve acp` mode and
    /// therefore has the full hostlib surface). Confirms:
    ///   1. `hostlib_code_index_rebuild` populates the index.
    ///   2. Two agents register with distinct ids.
    ///   3. A second `lock_try` on a path already held returns
    ///      `locked: false` and surfaces the holder agent id back.
    ///   4. A `lock_release` lets the contending agent take the lock.
    /// This is the cross-process semantics check the issue calls out
    /// before deleting the Swift implementation: same-VM contention is
    /// covered here, multi-VM contention is covered upstream by
    /// `harn-hostlib`'s `agents.rs` stress tests (PR burin-labs/harn#776).
    func testHostlibCodeIndexAgentRegistryAndLocksRoundTrip() async throws {
        // Spawns a real harn VM child via LightweightPipelineRunner; gated to
        // the non-required integration lane so an environmental subprocess
        // crash can't SIGBUS the whole required `swift test` run.
        try SubprocessIntegrationTestSupport.requireOptIn()
        try SubprocessIntegrationTestSupport.writeTrustedHostDispatchManifest(
            at: URL(fileURLWithPath: tempDir)
        )
        let hostRuntime = try SubprocessIntegrationTestSupport.hostRuntimeModuleLiteral(
            projectRoot: tempDir
        )
        let pipeline = """
        import { host_set_result } from \(hostRuntime)

        pipeline hostlib_code_index_smoke(harness: Harness) {
          const project_root = harness.env.get("HARN_PROJECT_ROOT") ?? "."
          const _ = harness.code_index.rebuild({root: project_root})
          const alice = harness.code_index.agent_register({name: "alice"})
          const bob = harness.code_index.agent_register({name: "bob"})
          const alice_lock = harness.code_index.lock_try({agent_id: alice, path: "src/value.ts"})
          const bob_lock = harness.code_index.lock_try({agent_id: bob, path: "src/value.ts"})
          const _ = harness.code_index.lock_release({agent_id: alice, path: "src/value.ts"})
          const bob_retry = harness.code_index.lock_try({agent_id: bob, path: "src/value.ts"})
          const _ = harness.code_index.lock_release({agent_id: bob, path: "src/value.ts"})
          const payload = json_stringify({
            alice: alice,
            bob: bob,
            alice_locked: alice_lock?.locked,
            bob_locked_initially: bob_lock?.locked,
            bob_holder: bob_lock?.holder,
            bob_locked_after_release: bob_retry?.locked,
          },)
          host_set_result(harness, payload)
          return payload
        }
        """

        let pipelineDirectory = URL(fileURLWithPath: tempDir)
            .appendingPathComponent(".burin/pipelines", isDirectory: true)
        try FileManager.default.createDirectory(
            at: pipelineDirectory,
            withIntermediateDirectories: true
        )
        let pipelinePath = pipelineDirectory
            .appendingPathComponent("hostlib-code-index-smoke.harn")
            .path
        try pipeline.write(toFile: pipelinePath, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: pipelinePath) }

        let runner = LightweightPipelineRunner(projectRoot: tempDir)
        guard let raw = try await runner.run(
            pipelinePath: pipelinePath,
            pipelineName: "hostlib_code_index_smoke",
            timeout: 30
        ) else {
            XCTFail("hostlib_code_index_smoke pipeline produced no result")
            return
        }
        let parsed = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
            "expected JSON dict, got: \(raw)"
        )

        let alice = try XCTUnwrap(parsed["alice"] as? Int, "alice id missing")
        let bob = try XCTUnwrap(parsed["bob"] as? Int, "bob id missing")
        XCTAssertGreaterThan(alice, 0)
        XCTAssertGreaterThan(bob, 0)
        XCTAssertNotEqual(alice, bob, "fresh registrations must produce distinct ids")

        XCTAssertEqual(parsed["alice_locked"] as? Bool, true)
        XCTAssertEqual(parsed["bob_locked_initially"] as? Bool, false)
        XCTAssertEqual(
            parsed["bob_holder"] as? Int, alice,
            "contention response must surface the holder id"
        )
        XCTAssertEqual(parsed["bob_locked_after_release"] as? Bool, true)
    }
}
