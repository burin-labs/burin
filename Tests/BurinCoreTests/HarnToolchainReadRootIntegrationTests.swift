import Foundation
import XCTest
import AcceptanceSupport
@testable import BurinCore

/// The registry in `spec/toolchain-read-roots.toml` must reach a confined bare
/// Harn run the same way it reaches `burin acp-serve`.
final class HarnToolchainReadRootIntegrationTests: XCTestCase {
    override func setUpWithError() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
    }

    /// A confined background pipeline must reach a toolchain the registry
    /// declares, and must not reach the same toolchain when nothing declares it.
    func testConfinedPipelineRunsAToolchainOnlyTheReadRootRegistryGrants() async throws {
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let home = FileManager.default.homeDirectoryForCurrentUser
        // Under home, Harn grants no toolchain directory unless one is declared.
        let toolchain = home.appendingPathComponent(".cache/burin-toolchain-probe-\(UUID().uuidString)", isDirectory: true)
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-toolchain-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let pipelineDirectory = projectRoot.appendingPathComponent(".burin/pipelines", isDirectory: true)
        try FileManager.default.createDirectory(at: toolchain.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: toolchain.appendingPathComponent("lib"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pipelineDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: toolchain)
            try? FileManager.default.removeItem(at: projectRoot)
        }
        try writeTrustedHostDispatchManifest(at: projectRoot)
        try "toolchain-payload-ok\n".write(to: toolchain.appendingPathComponent("lib/payload.txt"), atomically: true, encoding: .utf8)
        let tool = toolchain.appendingPathComponent("bin/verify")
        try "#!/bin/sh\ncat \"\(toolchain.path)/lib/payload.txt\"\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        let bundledPipeline = try XCTUnwrap(
            HarnVMBridge.resolvePipeline(named: "infra/refresh-context", projectRoot: projectRoot.path, workspaceTrust: .trusted)
        )
        let runtimeModule = URL(fileURLWithPath: bundledPipeline)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("lib/host/runtime.harn")
        try """
        import { host_set_result } from \(try jsonStringLiteral(runtimeModule.path))

        pipeline toolchain_probe(harness: Harness) {
          // Landlock refuses the spawn itself, which throws rather than returning an exit code.
          const attempt = try {
            harness.tools.run_command({mode: "argv", argv: [\(try jsonStringLiteral(tool.path))]})
          }
          const r = if is_ok(attempt) {
            unwrap(attempt)
          } else {
            nil
          }
          host_set_result(harness, json_stringify({exit: r?.exit_code ?? -1, out: r?.stdout ?? ""}))
        }
        """.write(to: pipelineDirectory.appendingPathComponent("toolchain-probe.harn"), atomically: true, encoding: .utf8)

        func probe() async throws -> [String: Any] {
            let runner = LightweightPipelineRunner(projectRoot: projectRoot.path, workspaceTrust: .trusted)
            let result = try await runner.run(pipeline: "toolchain-probe", timeout: 20)
            let text = try XCTUnwrap(result)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }

        // `pythonLocation` is a registry row: a declared installation directory.
        let key = "pythonLocation"
        let previous = ProcessInfo.processInfo.environment[key]
        defer { if let previous { setenv(key, previous, 1) } else { unsetenv(key) } }

        unsetenv(key)
        let refused = try await probe()
        // Seatbelt refuses the script's read (126); Landlock refuses the spawn (reported as -1).
        let refusedExit = try XCTUnwrap(refused["exit"] as? Int, "the command must run: \(refused)")
        XCTAssertNotEqual(refusedExit, 0, "negative control: an undeclared toolchain must stay unreadable")
        XCTAssertFalse((refused["out"] as? String ?? "").contains("toolchain-payload-ok"))

        setenv(key, toolchain.path, 1)
        let granted = try await probe()
        XCTAssertEqual(granted["exit"] as? Int, 0, "\(granted)")
        XCTAssertEqual(granted["out"] as? String, "toolchain-payload-ok\n")
    }

    /// Granting a toolchain root must not open the publish credentials inside it:
    /// Harn's credential list outranks every read grant.
    func testAGrantedToolchainRootStillRefusesItsPublishCredentials() async throws {
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        // A stand-in home, so no real credential file is created or read.
        let home = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/burin-credential-probe-\(UUID().uuidString)", isDirectory: true)
        let cargo = home.appendingPathComponent(".cargo", isDirectory: true)
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-credential-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let pipelineDirectory = projectRoot.appendingPathComponent(".burin/pipelines", isDirectory: true)
        try FileManager.default.createDirectory(at: cargo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pipelineDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: projectRoot)
        }
        try writeTrustedHostDispatchManifest(at: projectRoot)
        let readable = cargo.appendingPathComponent("config.toml")
        let credential = cargo.appendingPathComponent("credentials.toml")
        try "[build]\n".write(to: readable, atomically: true, encoding: .utf8)
        try "token = \"NOT-A-REAL-CREDENTIAL\"\n".write(to: credential, atomically: true, encoding: .utf8)
        let homeRoots = ToolchainReadRoot.resolved(environment: ["HOME": home.path])
        XCTAssertTrue(homeRoots.contains(ToolchainReadRoot.canonicalPath(cargo.path) ?? ""), "the registry must grant ~/.cargo")

        let bundledPipeline = try XCTUnwrap(
            HarnVMBridge.resolvePipeline(named: "infra/refresh-context", projectRoot: projectRoot.path, workspaceTrust: .trusted)
        )
        let runtimeModule = URL(fileURLWithPath: bundledPipeline)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("lib/host/runtime.harn")
        try """
        import { host_set_result } from \(try jsonStringLiteral(runtimeModule.path))

        pipeline credential_probe(harness: Harness) {
          const config = harness.tools.run_command({mode: "argv", argv: ["cat", \(try jsonStringLiteral(readable.path))]})
          const token = harness.tools.run_command({mode: "argv", argv: ["cat", \(try jsonStringLiteral(credential.path))]})
          host_set_result(harness, json_stringify({config: config.exit_code, token: token.exit_code, leaked: token.stdout}))
        }
        """.write(to: pipelineDirectory.appendingPathComponent("credential-probe.harn"), atomically: true, encoding: .utf8)

        let previous = ProcessInfo.processInfo.environment["HOME"]
        setenv("HOME", home.path, 1)
        defer { if let previous { setenv("HOME", previous, 1) } else { unsetenv("HOME") } }
        let runner = LightweightPipelineRunner(projectRoot: projectRoot.path, workspaceTrust: .trusted)
        let result = try await runner.run(pipeline: "credential-probe", timeout: 20)
        let text = try XCTUnwrap(result)
        let outcome = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(outcome["config"] as? Int, 0, "control: the granted toolchain root is readable: \(outcome)")
        XCTAssertEqual(outcome["token"] as? Int, 1, "cat must run and be refused the publish credential: \(outcome)")
        XCTAssertFalse((outcome["leaked"] as? String ?? "").contains("NOT-A-REAL-CREDENTIAL"))
    }
}
